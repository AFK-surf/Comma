import { useCommaMessages } from "@comma/i18n/react";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import {
  isReducedMotionEnabled,
  motionDistance,
  motionDuration,
  motionEasing,
  motionScale,
} from "@comma/ui/tokens";
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import {
  conversationMessageTurnKey,
  type ChatAssistantDraft,
  type ChatMessage,
} from "@comma/core/chat";
import { MessageRow } from "../rows/MessageRow";
import {
  messageRelationships,
  type RowRelationshipProps,
} from "./messageRelationships";
import {
  replyThreadDraft,
  replyThreadMessages,
  type ReplyThreadSelection,
} from "./replyThread";

type RowProps = Pick<
  Parameters<typeof MessageRow>[0],
  | "groupId"
  | "live"
  | "onDiscard"
  | "onOpenConversationRef"
  | "onPreviewLocalFile"
  | "onRetry"
  | "workspaceId"
>;

type ReplyThreadOverlayProps = {
  assistantDraft: ChatAssistantDraft | undefined;
  hiddenMessageIds?: ReadonlySet<string> | undefined;
  messages: readonly ChatMessage[];
  onExit: () => void;
  rows: RowProps;
  selection: ReplyThreadSelection | undefined;
};

/**
 * Collects the full reply-thread parent-chain closure first so follow-ups targeting a
 * hidden widget-only reply never drop out of the thread, then filters out hidden rows.
 */
export function visibleReplyThreadMessages(
  messages: readonly ChatMessage[],
  rootId: string,
  hiddenMessageIds?: ReadonlySet<string>
): ChatMessage[] {
  const members = replyThreadMessages(messages, rootId);
  if (!hiddenMessageIds || hiddenMessageIds.size === 0) return members;
  return members.filter((message) => !hiddenMessageIds.has(message.messageId));
}

/**
 * iMessage-style reply thread. The thread's messages leave their places in
 * the transcript and gather above the composer over a dimmed transcript;
 * closing sends each one back. The layer stays mounted through that exit.
 */
export function ReplyThreadOverlay({ selection, ...props }: ReplyThreadOverlayProps) {
  const [presented, setPresented] = useState(selection);
  // A thread handed over to the next one slides out while the next slides in.
  const [leaving, setLeaving] = useState<string>();
  if (selection && selection.rootId !== presented?.rootId) {
    if (presented && selection.advance) setLeaving(presented.rootId);
    setPresented(selection);
  } else if (
    selection &&
    presented &&
    selection.rootId === presented.rootId &&
    (selection.progress?.index !== presented.progress?.index ||
      selection.progress?.total !== presented.progress?.total)
  ) {
    setPresented(selection);
  }
  const closed = useCallback(() => setPresented(undefined), []);
  const left = useCallback(() => setLeaving(undefined), []);
  // Layers actively open now. Closing layers release the transcript immediately
  // on frame zero so their exit tail never swallows clicks or scrolls below.
  const inertHolds = useRef(0);
  const layers = [];
  if (presented) {
    const open = selection?.rootId === presented.rootId;
    layers.push(
      <ReplyThreadLayer
        key={presented.rootId}
        {...props}
        advance={presented.advance === true}
        closing={!open}
        inertHolds={inertHolds}
        leaving={false}
        onClosed={closed}
        progress={presented.progress}
        rootId={presented.rootId}
      />
    );
  }
  if (leaving !== undefined && leaving !== presented?.rootId) {
    layers.push(
      <ReplyThreadLayer
        key={leaving}
        {...props}
        advance={false}
        closing={false}
        inertHolds={inertHolds}
        leaving
        onClosed={left}
        progress={undefined}
        rootId={leaving}
      />
    );
  }
  // One keyed list, so a layer keeps its identity when it starts leaving.
  return layers.length > 0 ? <>{layers}</> : null;
}

const TRANSCRIPT_COLUMN = ".comma-chat-scroll-viewport .comma-chat-column";
const OVERLAY_VIEWPORT = ".comma-chat-reply-thread-viewport";
const PRIMARY_FLIGHT_SURFACES = [
  ".comma-chat-user-bubble",
  ".markdown-stream-bubble",
  ".markdown-stream",
  ".comma-question-card",
  ".comma-agent-card",
  ".comma-chat-widget",
  ".comma-chat-task-cards",
  ".comma-chat-block-extras",
  ".comma-chat-assistant-response-body",
] as const;

function ReplyThreadLayer({
  advance,
  assistantDraft,
  closing,
  hiddenMessageIds,
  inertHolds,
  leaving,
  messages,
  onClosed,
  onExit,
  progress,
  rootId,
  rows,
}: Omit<ReplyThreadOverlayProps, "selection"> & {
  /** Enters sideways, taking over from the thread before it. */
  advance: boolean;
  closing: boolean;
  /** Layers of this overlay holding the transcript inert. */
  inertHolds: { current: number };
  /** Slides out sideways for the thread taking over; the backdrop stays. */
  leaving: boolean;
  onClosed: () => void;
  progress: { index: number; total: number } | undefined;
  rootId: string;
}) {
  const messagesApi = useCommaMessages();
  const layerRef = useRef<HTMLElement>(null);
  const columnRef = useRef<HTMLDivElement>(null);
  const computedSnapshot = useMemo(() => {
    const rawMembers = replyThreadMessages(messages, rootId);
    const draft = replyThreadDraft(assistantDraft, rawMembers);
    const members =
      hiddenMessageIds && hiddenMessageIds.size > 0
        ? rawMembers.filter((message) => !hiddenMessageIds.has(message.messageId))
        : rawMembers;
    const all = draft ? [...members, draft] : members;
    const keys = new Map<string, string>();
    for (const message of all) {
      keys.set(message.messageId, conversationMessageTurnKey(message));
    }
    return {
      draftId: draft?.messageId,
      rowKeyByMessageId: keys,
      thread: all,
      threadDraft: draft ? assistantDraft : undefined,
    };
  }, [assistantDraft, hiddenMessageIds, messages, rootId]);
  // Freeze the rendered thread snapshot once exit starts so incoming messages or
  // streaming tokens neither mount un-animated rows nor restart exit flights.
  const snapshotRef = useRef(computedSnapshot);
  if (!closing && !leaving) {
    snapshotRef.current = computedSnapshot;
  }
  const { draftId, rowKeyByMessageId, thread, threadDraft } =
    closing || leaving ? snapshotRef.current : computedSnapshot;
  const rowKeyByMessageIdRef = useRef(computedSnapshot.rowKeyByMessageId);
  rowKeyByMessageIdRef.current = computedSnapshot.rowKeyByMessageId;
  const relationships = useMemo(() => {
    const { positions } = messageRelationships(thread);
    const tails = new Set(
      thread
        .filter((message, index) => {
          const next = thread[index + 1];
          return (
            !next ||
            message.role !== next.role ||
            message.platformSource !== next.platformSource ||
            (message.role === "user" && message.createdBy !== next.createdBy)
          );
        })
        .map((message) => message.messageId)
    );
    return { positions, tails };
  }, [thread]);
  const rowRelationship = (messageId: string): RowRelationshipProps => {
    const position = relationships.positions.get(messageId);
    return {
      bubbleTail: relationships.tails.has(messageId),
      groupFirst: position?.first,
      groupLast: position?.last,
    };
  };

  // Transcript rows and connector paths this layer stands in for, hidden while
  // their copies are up here and shown again once the copies have flown back.
  const hidden = useRef(new Map<string, HTMLElement>());
  const hiddenLines = useRef(new Set<SVGPathElement>());
  const placed = useRef(new Set<string>());
  const lastRowTops = useRef(new Map<string, number>());
  const interruptedExits = useRef(
    new Map<string, { opacity: number; rect: DOMRect }>()
  );
  // The streaming answer shown last pass. The committed message that replaces
  // it has a new id, but it is the same answer and must not enter again.
  const shownDraftId = useRef<string | undefined>(undefined);

  const syncHiddenLines = useCallback((layer: HTMLElement) => {
    const svg = layer.parentElement?.querySelector<SVGSVGElement>(
      `${TRANSCRIPT_COLUMN} .comma-chat-reply-lines`
    );
    if (!svg || hidden.current.size === 0) return;
    for (const line of svg.querySelectorAll<SVGPathElement>("path")) {
      const src = line.dataset.replySource;
      const dst = line.dataset.replyTarget;
      if ((src && hidden.current.has(src)) || (dst && hidden.current.has(dst))) {
        hiddenLines.current.add(line);
        line.style.visibility = "hidden";
      }
    }
  }, []);

  const hideSource = useCallback(
    (layer: HTMLElement, messageId: string) => {
      const source = transcriptRow(layer, messageId);
      if (source && !hidden.current.has(messageId)) {
        hidden.current.set(messageId, source);
      }
      if (source) source.style.visibility = "hidden";
      syncHiddenLines(layer);
      return source;
    },
    [syncHiddenLines]
  );

  const restoreSources = useCallback((animateChrome: boolean) => {
    const revealChrome = animateChrome && !isReducedMotionEnabled();
    for (const source of new Set(hidden.current.values())) {
      source.style.visibility = "";
      if (revealChrome) {
        const preview = source.querySelector<HTMLElement>(
          ":scope > .comma-chat-reply-preview"
        );
        if (preview && typeof preview.animate === "function") {
          preview.animate([{ opacity: 0 }, {}], {
            duration: motionDuration.stateChange,
            easing: motionEasing.smoothOut,
          });
        }
      }
    }
    hidden.current.clear();
    for (const line of hiddenLines.current) {
      line.style.visibility = "";
      if (revealChrome && typeof line.animate === "function") {
        line.animate([{ opacity: 0 }, {}], {
          duration: motionDuration.stateChange,
          easing: motionEasing.smoothOut,
        });
      }
    }
    hiddenLines.current.clear();
  }, []);

  const active = !closing && !leaving;
  useLayoutEffect(() => {
    if (!active) return;
    const layer = layerRef.current;
    const transcript = layer?.parentElement?.querySelector<HTMLElement>(
      ".comma-chat-scroll-viewport"
    );
    if (!layer || !transcript) return;
    inertHolds.current += 1;
    transcript.inert = true;
    return () => {
      inertHolds.current -= 1;
      if (inertHolds.current === 0) transcript.inert = false;
    };
  }, [active, inertHolds]);

  useLayoutEffect(() => {
    const layer = layerRef.current;
    const svg = layer?.parentElement?.querySelector<SVGSVGElement>(
      `${TRANSCRIPT_COLUMN} .comma-chat-reply-lines`
    );
    if (!layer || !svg || typeof MutationObserver === "undefined") return;
    const observer = new MutationObserver(() => syncHiddenLines(layer));
    observer.observe(svg, { childList: true });
    return () => observer.disconnect();
  }, [syncHiddenLines]);

  useLayoutEffect(() => () => restoreSources(false), [restoreSources]);

  // Each copy enters once: from its transcript bubble when that row is in view,
  // otherwise rising into place. Later arrivals (the reader's reply, the
  // Agent's answer) glide existing copies up (FLIP) while rising crisply into
  // the bottom slot; pending->server user commits keep their turn key and stay
  // completely steady.
  useLayoutEffect(() => {
    const layer = layerRef.current;
    const column = columnRef.current;
    if (!layer || !column || closing || leaving) return;
    const firstPass = placed.current.size === 0;
    let handoff =
      shownDraftId.current !== undefined &&
      shownDraftId.current !== draftId &&
      !thread.some((message) => message.messageId === shownDraftId.current);
    shownDraftId.current = draftId;
    const viewport = layer.querySelector<HTMLElement>(OVERLAY_VIEWPORT);
    if (viewport) viewport.scrollTop = viewport.scrollHeight;
    const reduced = isReducedMotionEnabled();
    const bounds = layer.getBoundingClientRect();
    const articles = [
      ...column.querySelectorAll<HTMLElement>("article[data-message-id]"),
    ];

    const existingRows: { element: HTMLElement; key: string }[] = [];
    const enteringRows: {
      element: HTMLElement;
      interruptedFrom: { opacity: number; rect: DOMRect } | undefined;
      key: string;
      source: HTMLElement | null;
    }[] = [];

    for (const row of articles) {
      const id = row.dataset.messageId!;
      const key = rowKeyByMessageId.get(id) ?? id;
      const source = hideSource(layer, id);
      if (placed.current.has(key)) {
        existingRows.push({ element: row, key });
        continue;
      }
      placed.current.add(key);
      if (
        handoff &&
        thread.find((message) => message.messageId === id)?.role === "assistant"
      ) {
        handoff = false;
        existingRows.push({ element: row, key });
        continue;
      }
      const interruptedFrom = interruptedExits.current.get(key);
      interruptedExits.current.delete(key);
      enteringRows.push({ element: row, interruptedFrom, key, source });
    }
    interruptedExits.current.clear();

    // When a new reply or response arrives inside an already-open thread,
    // glide existing gathered bubbles upward into their new slots instead of
    // snapping them up in one frame.
    if (!firstPass && enteringRows.length > 0 && !reduced) {
      for (const { element, key } of existingRows) {
        const hadAnimation = hasRunningAnimations(element);
        const liveTop = hadAnimation
          ? flightAnchorRect(element).top - bounds.top
          : undefined;
        const parsedOpacity = hadAnimation
          ? Number.parseFloat(getComputedStyle(element).opacity)
          : 1;
        const liveOpacity = Number.isFinite(parsedOpacity) ? parsedOpacity : 1;
        cancelRowAnimations(element);
        const restTop = flightAnchorRect(element).top - bounds.top;
        const prevTop = liveTop ?? lastRowTops.current.get(key);
        lastRowTops.current.set(key, restTop);
        if (
          (prevTop !== undefined && Math.abs(prevTop - restTop) >= 1) ||
          liveOpacity < 0.99
        ) {
          const deltaY = prevTop !== undefined ? prevTop - restTop : 0;
          startAnimation(
            element,
            [
              {
                opacity: liveOpacity,
                transform: Math.abs(deltaY) < 0.5 ? "none" : `translateY(${deltaY}px)`,
              },
              { opacity: 1, transform: "none" },
            ],
            {
              duration: motionDuration.spatialMove,
              easing: motionEasing.surfaceSmoothOut,
            }
          );
        }
      }
    }

    for (const { element: row, interruptedFrom, key, source } of enteringRows) {
      cancelRowAnimations(row);
      const to = flightAnchorRect(row);
      lastRowTops.current.set(key, to.top - bounds.top);
      if (interruptedFrom && !reduced) {
        startAnimation(
          row,
          [
            {
              opacity: interruptedFrom.opacity,
              transform: `translate(${interruptedFrom.rect.left - to.left}px, ${interruptedFrom.rect.top - to.top}px)`,
            },
            { opacity: 1, transform: "none" },
          ],
          {
            duration: motionDuration.replyThreadExit,
            easing: motionEasing.drawer,
          }
        );
        continue;
      }
      const from = source ? flightAnchorRect(source) : undefined;
      if (firstPass && advance) {
        startAnimation(
          row,
          [
            {
              opacity: 0,
              transform: reduced
                ? "none"
                : `translateX(${motionDistance.replyThreadAdvance}px) scale(${motionScale.menuEnter})`,
            },
            { opacity: 1, transform: "none" },
          ],
          {
            duration: reduced
              ? motionDuration.stateChange
              : motionDuration.replyThreadEnter,
            easing: motionEasing.drawer,
          }
        );
      } else if (firstPass && !reduced && from && intersects(from, bounds)) {
        startAnimation(
          row,
          [
            {
              transform: `translate(${from.left - to.left}px, ${from.top - to.top}px)`,
            },
            { transform: "none" },
          ],
          { duration: motionDuration.replyThreadEnter, easing: motionEasing.drawer }
        );
      } else {
        startAnimation(
          row,
          [
            {
              opacity: 0,
              transform: reduced
                ? "none"
                : `translateY(${motionDistance.revealItem}px) scale(${motionScale.menuEnter})`,
            },
            { opacity: 1, transform: "none" },
          ],
          {
            duration: reduced
              ? motionDuration.stateChange
              : firstPass
                ? motionDuration.replyThreadEnter
                : motionDuration.feedbackOut,
            easing: motionEasing.surfaceSmoothOut,
          }
        );
      }
    }

    const recordTops = () => {
      const currentLayer = layerRef.current;
      const currentColumn = columnRef.current;
      if (!currentLayer || !currentColumn) return;
      const topEdge = currentLayer.getBoundingClientRect().top;
      const nextTops = new Map<string, number>();
      for (const row of currentColumn.querySelectorAll<HTMLElement>(
        "article[data-message-id]"
      )) {
        if (hasRunningAnimations(row)) continue;
        const id = row.dataset.messageId!;
        const key = rowKeyByMessageId.get(id) ?? id;
        nextTops.set(key, flightAnchorRect(row).top - topEdge);
      }
      for (const [key, value] of nextTops) {
        lastRowTops.current.set(key, value);
      }
    };
    for (const row of articles) {
      const id = row.dataset.messageId!;
      const key = rowKeyByMessageId.get(id) ?? id;
      if (!hasRunningAnimations(row)) {
        lastRowTops.current.set(key, flightAnchorRect(row).top - bounds.top);
      }
    }
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(recordTops);
    observer.observe(column);
    return () => observer.disconnect();
  }, [advance, closing, draftId, hideSource, leaving, rowKeyByMessageId, thread]);

  // Handing over slides every copy out sideways; the rows behind the backdrop
  // show again once it is gone.
  useLayoutEffect(() => {
    if (!leaving) return;
    const column = columnRef.current;
    if (!column) {
      onClosed();
      return;
    }
    const reduced = isReducedMotionEnabled();
    const articles = [
      ...column.querySelectorAll<HTMLElement>("article[data-message-id]"),
    ];
    const animations = articles.map((row) => {
      cancelRowAnimations(row);
      return startAnimation(
        row,
        [
          { opacity: 1, transform: "none" },
          {
            opacity: 0,
            transform: reduced
              ? "none"
              : `translateX(${-motionDistance.replyThreadAdvance}px) scale(${motionScale.menuEnter})`,
          },
        ],
        {
          duration: reduced
            ? motionDuration.stateChange
            : motionDuration.replyThreadExit,
          easing: motionEasing.surfaceSmoothOut,
          fill: "forwards",
        }
      );
    });
    let cancelled = false;
    void Promise.allSettled(animations.map((anim) => anim?.finished)).then(() => {
      if (!cancelled) onClosed();
    });
    return () => {
      cancelled = true;
      for (const anim of animations) anim?.cancel();
    };
  }, [leaving, onClosed]);

  // Closing sends each copy back to its bubble in the transcript, then restores
  // the hidden rows without an opacity dip or vertical jump.
  useLayoutEffect(() => {
    if (!closing) return;
    const layer = layerRef.current;
    const column = columnRef.current;
    if (!layer || !column) {
      onClosed();
      return;
    }
    const exitStates = interruptedExits.current;
    const keysAtClose = snapshotRef.current.rowKeyByMessageId;
    const placedKeys = placed.current;
    const reduced = isReducedMotionEnabled();
    const articles = [
      ...column.querySelectorAll<HTMLElement>("article[data-message-id]"),
    ];
    if (reduced) {
      restoreSources(true);
      const animations = articles.map((row) => {
        cancelRowAnimations(row);
        return startAnimation(row, [{ opacity: 1 }, { opacity: 0 }], {
          duration: motionDuration.stateChange,
          easing: motionEasing.surfaceSmoothOut,
          fill: "forwards",
        });
      });
      let cancelled = false;
      void Promise.allSettled(animations.map((anim) => anim?.finished)).then(() => {
        if (!cancelled) onClosed();
      });
      return () => {
        cancelled = true;
        for (const anim of animations) anim?.cancel();
      };
    }

    const bounds = layer.getBoundingClientRect();
    // Capture live on-screen rects before cancelling any running enter/FLIP
    // animations so interrupting mid-flight reverses from the exact pixel.
    const liveFrom = new Map<HTMLElement, { opacity: number; rect: DOMRect }>();
    for (const row of articles) {
      const opacity = Number.parseFloat(getComputedStyle(row).opacity);
      liveFrom.set(row, {
        opacity: Number.isFinite(opacity) ? opacity : 1,
        rect: flightAnchorRect(row),
      });
      cancelRowAnimations(row);
    }

    const animations = articles.map((row) => {
      const live = liveFrom.get(row)!;
      const rest = flightAnchorRect(row);
      const startX = live.rect.left - rest.left;
      const startY = live.rect.top - rest.top;
      const startTransform =
        Math.abs(startX) < 0.5 && Math.abs(startY) < 0.5
          ? "none"
          : `translate(${startX}px, ${startY}px)`;

      const messageId = row.dataset.messageId;
      const source = messageId ? transcriptRow(layer, messageId) : null;
      const to = source ? flightAnchorRect(source) : undefined;
      if (to && intersects(to, bounds)) {
        return startAnimation(
          row,
          [
            { opacity: live.opacity, transform: startTransform },
            {
              opacity: 1,
              transform: `translate(${to.left - rest.left}px, ${to.top - rest.top}px)`,
            },
          ],
          {
            duration: motionDuration.replyThreadExit,
            easing: motionEasing.drawer,
            fill: "forwards",
          }
        );
      }

      // Off-viewport target (e.g. a reply sent into an older thread whose
      // canonical position sits down at the tail of the transcript): settle
      // toward its direction in the timeline with subtle scale rather than a
      // flat opacity-only fade.
      const travelY =
        to && to.bottom <= bounds.top
          ? -motionDistance.revealItem
          : motionDistance.revealItem;
      return startAnimation(
        row,
        [
          { opacity: live.opacity, transform: startTransform },
          {
            opacity: 0,
            transform: `translate(${startX}px, ${startY + travelY}px) scale(${motionScale.replyThreadExit})`,
          },
        ],
        {
          duration: motionDuration.replyThreadExit,
          easing: motionEasing.surfaceSmoothOut,
          fill: "forwards",
        }
      );
    });

    let cancelled = false;
    void Promise.allSettled(animations.map((anim) => anim?.finished)).then(() => {
      if (cancelled) return;
      restoreSources(true);
      onClosed();
    });
    return () => {
      cancelled = true;
      for (const row of articles) {
        const id = row.dataset.messageId;
        if (!id) continue;
        const key = rowKeyByMessageIdRef.current.get(id) ?? keysAtClose.get(id) ?? id;
        const opacity = Number.parseFloat(getComputedStyle(row).opacity);
        exitStates.set(key, {
          opacity: Number.isFinite(opacity) ? opacity : 1,
          rect: flightAnchorRect(row),
        });
        placedKeys.delete(key);
      }
      for (const anim of animations) anim?.cancel();
    };
  }, [closing, onClosed, restoreSources]);

  // The composer keeps keyboard focus while the thread is open, and Escape
  // there closes it; a click on the dimmed space is the pointer's way out.
  useEffect(() => {
    const layer = layerRef.current;
    if (!layer) return;
    const exitOnEmptySpace = (event: globalThis.MouseEvent) => {
      const target = event.target;
      if (
        target instanceof Element &&
        target.closest('article, button, a, [data-slot="scroll-area-scrollbar"]')
      )
        return;
      onExit();
    };
    layer.addEventListener("click", exitOnEmptySpace);
    return () => layer.removeEventListener("click", exitOnEmptySpace);
  }, [onExit]);

  return (
    <section
      aria-label={messagesApi.chat_reply_thread()}
      className="comma-chat-reply-thread"
      data-enter={advance ? "advance" : undefined}
      data-state={leaving ? "leaving" : closing ? "closing" : "open"}
      data-testid="chat-reply-thread"
      ref={layerRef}
    >
      <div aria-hidden className="comma-chat-reply-thread-backdrop" />
      <ScrollArea
        className="relative z-[1] min-h-0 flex-1"
        contentClassName="comma-chat-reply-thread-content"
        edgeEffect="mask"
        viewportClassName="comma-chat-reply-thread-viewport"
      >
        <div
          className="comma-chat-column comma-chat-reply-thread-column"
          ref={columnRef}
        >
          {progress ? (
            <output
              aria-label={messagesApi.chat_reply_thread_progress({
                index: progress.index,
                total: progress.total,
              })}
              className="comma-chat-reply-thread-progress"
            >
              {progress.index} / {progress.total}
            </output>
          ) : null}
          {/* Gathered together the messages are visibly one thread: no connectors. */}
          {thread.map((message) => (
            <MessageRow
              key={rowKeyByMessageId.get(message.messageId) ?? message.messageId}
              {...rowRelationship(message.messageId)}
              {...rows}
              chainState={undefined}
              draft={message.messageId === draftId ? threadDraft : undefined}
              message={message}
              referenceMode="link"
              showActions={false}
            />
          ))}
        </div>
      </ScrollArea>
    </section>
  );
}

function transcriptRow(layer: HTMLElement, messageId: string) {
  return (
    layer.parentElement
      ?.querySelector(TRANSCRIPT_COLUMN)
      ?.querySelector<HTMLElement>(
        `article[data-message-id="${CSS.escape(messageId)}"]`
      ) ?? null
  );
}

function hasRunningAnimations(row: HTMLElement) {
  return (
    typeof row.getAnimations === "function" &&
    row.getAnimations().some((animation) => animation.playState === "running")
  );
}

function cancelRowAnimations(row: HTMLElement) {
  if (typeof row.getAnimations !== "function") return;
  for (const animation of row.getAnimations()) {
    animation.cancel();
  }
}

// Hosts without the Web Animations API (tests, older engines) skip the motion.
function startAnimation(
  row: HTMLElement,
  keyframes: Keyframe[],
  options: KeyframeAnimationOptions
): Animation | undefined {
  return typeof row.animate === "function"
    ? row.animate(keyframes, options)
    : undefined;
}

function flightAnchorRect(article: HTMLElement): DOMRect {
  for (const selector of PRIMARY_FLIGHT_SURFACES) {
    const surface = article.querySelector<HTMLElement>(selector);
    if (!surface) continue;
    const rect = surface.getBoundingClientRect();
    if (rect.width > 0 && rect.height > 0) return rect;
  }
  return article.getBoundingClientRect();
}

function intersects(rect: DOMRect, bounds: DOMRect) {
  return rect.bottom > bounds.top && rect.top < bounds.bottom && rect.height > 0;
}
