import { uiClock, type CancelUiTimer } from "../../clock";
import {
  type MouseEvent as ReactMouseEvent,
  type ReactNode,
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useReducer,
  useRef,
  useState,
} from "react";
import { createPortal } from "react-dom";
import { useCommaMessages } from "@comma/i18n/react";
import { afterAnimations, isReducedMotionEnabled, motionEasing } from "../../tokens";
import {
  CheckIcon,
  ChevronLeftSmallIcon,
  ChevronRightSmallIcon,
  CopyIcon,
  DownloadIcon,
  LoadingCircleIcon,
  ShapesPlusXSquareCircleIcon,
} from "../icons";
import { copyWithFeedback } from "../toast";
import {
  isNativeSurfaceHiding,
  useNativeSurfaceHiding,
} from "../native-surface/nativeSurfaceSuppression";
import { cx } from "../utils";
import { ChatPanelImageFilmstrip } from "./ChatPanelImageFilmstrip";
import { type ChatPanelMediaDownloadAction } from "./ChatPanelMediaDownload";
import {
  ChatPanelMediaDownloadControl,
  useChatPanelMediaDownloadController,
} from "./ChatPanelMediaDownloadControl";
import { ChatPanelMediaPreview } from "./ChatPanelMediaPreview";
import { useKeyboardFocusMotion } from "./useKeyboardFocusMotion";
import { usePointerPressFeedback } from "./usePointerPressFeedback";

export interface ChatPanelImageGroupImage {
  alt: string;
  /** Stable identifier used to anchor deck/viewer selection when slots are inserted or removed. */
  id?: string;
  /** Optional full-resolution loader invoked on demand when the preview viewer opens or navigates to this image. */
  loadFullImage?: (signal?: AbortSignal) => Promise<Blob | undefined>;
  /** True while this slot's preview is still loading: renders an equal-sized non-interactive placeholder card. */
  loading?: boolean;
  onContextMenu?: (event: ReactMouseEvent<HTMLElement>) => void;
  onDragStart?: (event: React.DragEvent<HTMLElement>) => void;
  onCopy?: () => Promise<boolean | void> | boolean | void;
  /** Opens/focuses this generated image in the Task's Whiteboard (Slice 1 natural entry). */
  onOpenWhiteboard?: () => void;
  download?: ChatPanelMediaDownloadAction;
  src: string;
  /** The image is still uploading: the card dims it under a spinner. */
  uploading?: boolean;
  /** Optional overlay rendered inside the card frame over the image (e.g. refraction reveal). */
  overlay?: ReactNode;
}

export interface ChatPanelImageGroupProps {
  /** Alignment of the stack, toggle pill, and expanded row. Defaults to `"end"` (user messages). */
  align?: "start" | "end";
  className?: string;
  /** Groups larger than three images start stacked unless this is set. */
  defaultExpanded?: boolean;
  images: ChatPanelImageGroupImage[];
  onExpandedChange?: (expanded: boolean) => void;
  previewTitle?: string;
}

export type ChatPanelImageGroupStackSlot =
  | "0"
  | "r1"
  | "r2"
  | "l1"
  | "l2"
  | "hidden-right"
  | "hidden-left";

/** Groups with more images than this collapse into the stacked deck. */
const STACK_THRESHOLD = 3;
/** Fan depths that stay visible on each side of the front card. */
const VISIBLE_SIDE_DEPTH = 2;
/**
 * Frame-measured from the reference capture (60fps): motion spans ~19 frames
 * with ~80% of the travel in the first third — a fast throw with a long,
 * spring-like settle and no second bounce.
 */
const FLIGHT_DURATION_MS = 320;
/** Fraction of the flight when the thrown card slips under the new front. */
const FLIGHT_LAYER_SWAP_AT = 0.6;
/** Mirrors --chat-panel-image-group-flip-duration in the stylesheet. */
const FLIP_DURATION_MS = 240;
/** Depth-ordered cascade offsets while the deck unfurls or regathers. */
const FLIP_EXPAND_STAGGER_MS = 12;
const FLIP_COLLAPSE_STAGGER_MS = 8;
const FLIP_CLEANUP_BUFFER_MS = 80;
/** Shared-element FLIP durations for opening and closing the image preview. */
const SHARED_OPEN_DURATION_MS = 280;
const SHARED_CLOSE_DURATION_MS = 260;

interface SharedElementRect {
  height: number;
  left: number;
  top: number;
  width: number;
}

interface SharedElementFlight {
  alt: string;
  fromRadius: string;
  fromRect: SharedElementRect;
  index: number;
  phase: "opening" | "closing";
  src: string;
  toRadius?: string;
  toRect?: SharedElementRect;
}

const measureElementRect = (element: Element | null): SharedElementRect | null => {
  if (!element) return null;
  const rect = element.getBoundingClientRect();
  if (rect.width <= 0 || rect.height <= 0) return null;
  return {
    height: rect.height,
    left: rect.left,
    top: rect.top,
    width: rect.width,
  };
};

const measureActiveFilmstripSlideRect = (): SharedElementRect | null => {
  if (typeof document === "undefined") return null;
  const slide = document.querySelector<HTMLImageElement>(
    '.chat-panel-media-preview-modal[data-variant="filmstrip"] .chat-panel-image-filmstrip-slide:not([aria-hidden="true"])'
  );
  return measureElementRect(slide);
};

const CopyStateIcon = ({ copied }: { copied: boolean }) => (
  <span
    aria-hidden="true"
    className="t-icon-swap size-3.5"
    data-state={copied ? "b" : "a"}
    data-swap-blur="none"
  >
    <span className="t-icon inline-flex size-3.5" data-icon="a">
      <CopyIcon className="size-3.5" />
    </span>
    <span className="t-icon inline-flex size-3.5" data-icon="b">
      <CheckIcon className="size-3.5 text-fg-success-primary" />
    </span>
  </span>
);

interface ImageGroupBrowseState {
  frontId: string | undefined;
  frontIndex: number;
  leftCount: number;
}

type ImageGroupBrowseAction =
  | {
      count: number;
      frontId: string | undefined;
      nextIndex: number;
      step: 1 | -1;
      type: "rotate-deck";
    }
  | {
      count: number;
      frontId: string | undefined;
      index: number;
      type: "align-preview";
    };

const normalizedImageIndex = (index: number, count: number): number =>
  count > 0 ? ((index % count) + count) % count : 0;

const imageIdentity = (
  image: ChatPanelImageGroupImage | undefined
): string | undefined => (image ? (image.id ?? (image.src || undefined)) : undefined);

const imageGroupBrowseReducer = (
  state: ImageGroupBrowseState,
  action: ImageGroupBrowseAction
): ImageGroupBrowseState => {
  if (action.count <= 0) return { frontId: undefined, frontIndex: 0, leftCount: 0 };

  if (action.type === "rotate-deck") {
    const leftCount = Math.min(Math.max(state.leftCount, 0), action.count - 1);
    return {
      frontId: action.frontId,
      frontIndex: normalizedImageIndex(action.nextIndex, action.count),
      leftCount:
        action.step === 1
          ? Math.min(leftCount + 1, action.count - 1)
          : Math.max(leftCount - 1, 0),
    };
  }

  const index = Math.min(Math.max(action.index, 0), action.count - 1);
  if (
    state.frontId === action.frontId &&
    normalizedImageIndex(state.frontIndex, action.count) === index
  ) {
    return {
      frontId: action.frontId,
      frontIndex: index,
      leftCount: Math.min(Math.max(state.leftCount, 0), action.count - 1),
    };
  }
  return { frontId: action.frontId, frontIndex: index, leftCount: index };
};

/**
 * The deck is a cyclic browse with a history boundary: `leftCount` cards
 * already flipped past sit fanned on the LEFT of the front card, the rest
 * wait fanned on the RIGHT (the default state is everything on the right).
 * Each side shows up to two depths; deeper cards park hidden at that side's
 * deepest angle, so rotation never runs out of cards in either direction.
 */
export const stackSlotForDistance = (
  index: number,
  frontIndex: number,
  count: number,
  leftCount = 0
): ChatPanelImageGroupStackSlot => {
  if (count <= 0) return "hidden-right";
  const distance = (((index - frontIndex) % count) + count) % count;
  if (distance === 0) return "0";
  const rightSpan = count - 1 - Math.min(Math.max(leftCount, 0), count - 1);
  if (distance <= rightSpan) {
    return distance <= VISIBLE_SIDE_DEPTH
      ? (`r${distance}` as ChatPanelImageGroupStackSlot)
      : "hidden-right";
  }
  const leftDepth = count - distance;
  return leftDepth <= VISIBLE_SIDE_DEPTH
    ? (`l${leftDepth}` as ChatPanelImageGroupStackSlot)
    : "hidden-left";
};

const stackDepthForSlot = (slot: ChatPanelImageGroupStackSlot): number => {
  if (slot === "0") return 3;
  if (slot === "r1" || slot === "l1") return 2;
  if (slot === "r2" || slot === "l2") return 1;
  return 0;
};

interface LayoutBox {
  height: number;
  left: number;
  top: number;
  width: number;
}

const layoutBoxOf = (element: HTMLElement): LayoutBox => ({
  height: element.offsetHeight,
  left: element.offsetLeft,
  top: element.offsetTop,
  width: element.offsetWidth,
});

/** Decomposes a computed 2D matrix into the translate/rotate/scale it encodes. */
const decomposeTransform = (value: string) => {
  const identity = { rotation: 0, scale: 1, x: 0, y: 0 };
  if (!value || value === "none") return identity;
  const match = /matrix\(([^)]+)\)/.exec(value);
  if (!match?.[1]) return identity;
  const [a = 1, b = 0, , , e = 0, f = 0] = match[1].split(",").map(Number);
  return {
    rotation: (Math.atan2(b, a) * 180) / Math.PI,
    scale: Math.hypot(a, b),
    x: e,
    y: f,
  };
};

interface CapturedCard {
  box: LayoutBox;
  depth: number;
  opacity: number;
  rotation: number;
  scale: number;
  x: number;
  y: number;
}

interface PendingFlip {
  cards: Map<number, CapturedCard>;
  wrapperHeight: number;
  wrapperLeft: number;
  wrapperTop: number;
}

interface PendingFlight {
  element: HTMLElement;
  fromOpacity: string;
  fromTransform: string;
  step: 1 | -1;
}

/**
 * Stacked deck for user-uploaded images: more than three images collapse into
 * a rotated card fan with an "N Images" pill and hover chevrons on both
 * edges. Browsing is a cyclic two-pile flip-through — the left chevron sends
 * the front card onto the left history fan and reveals the next image, the
 * right chevron returns it to the right fan — so the deck never runs out in
 * either direction. Expanding lays the images out as a plain wrapping row.
 * Files never take part in this layout — callers render them separately —
 * and the component carries no entry animation of its own, so
 * outgoing-message flights (the text bubble animation) leave it untouched.
 *
 * A lone image is not a deck: it keeps its own ratio inside a bounded frame,
 * so a wide screenshot shows whole instead of cropped to a portrait card.
 *
 * The 3:4 card crop is purely visual (`object-fit: cover` on the preview):
 * thumbnail cards render `src` (which may be a station thumbnail when remote
 * previews are requested with `thumb=1`), and the preview viewer upgrades to
 * the full original bytes on demand via `loadFullImage` while showing the
 * image complete via `object-fit: contain`.
 */
export const ChatPanelImageGroup = ({
  align = "end",
  className,
  defaultExpanded = false,
  images,
  onExpandedChange,
  previewTitle,
}: ChatPanelImageGroupProps) => {
  const messages = useCommaMessages();
  const cardsId = useId();
  const [expanded, setExpanded] = useState(defaultExpanded);
  const [browseState, dispatchBrowse] = useReducer(imageGroupBrowseReducer, {
    frontId: undefined,
    frontIndex: 0,
    leftCount: 0,
  });
  const [copyState, setCopyState] = useState<"idle" | "copied" | "error">("idle");
  const [singleCardNarrow, setSingleCardNarrow] = useState(false);
  const [previewOpen, setPreviewOpen] = useState(false);
  const [previewInstantMotion, setPreviewInstantMotion] = useState(false);
  const [sharedFlight, setSharedFlight] = useState<SharedElementFlight | null>(null);
  const cardsRef = useRef<HTMLDivElement | null>(null);
  const cardElementsRef = useRef<(HTMLElement | null)[]>([]);
  const previewReturnFocusRef = useRef<HTMLElement | null>(null);
  const copyResetTimerRef = useRef<CancelUiTimer | null>(null);
  const sharedLayerRef = useRef<HTMLDivElement | null>(null);
  const sharedAnimationRef = useRef<Animation | null>(null);
  const nativeSurfaceHiding = useNativeSurfaceHiding();
  // The opening flight stays unmounted, with its card visible, until the
  // native surface is gone: it would otherwise float over scrolling content.
  const openingFlightWaiting = nativeSurfaceHiding && sharedFlight?.phase === "opening";
  const sharedFlightIdRef = useRef(0);
  const sharedFlightPhaseRef = useRef<SharedElementFlight["phase"] | null>(null);
  const pendingFlightRef = useRef<PendingFlight | null>(null);
  const activeFlightsRef = useRef(
    new Map<HTMLElement, { animation: Animation; timer: CancelUiTimer }>()
  );
  const pendingFlipRef = useRef<PendingFlip | null>(null);
  const flipCleanupRef = useRef<(() => void) | null>(null);
  const keyboardFocusMotion = useKeyboardFocusMotion();
  const pressFeedback = usePointerPressFeedback<HTMLButtonElement>();

  const count = images.length;
  const stackable = count > STACK_THRESHOLD;
  const isExpanded = stackable ? expanded : true;
  const anchoredIndex =
    browseState.frontId !== undefined
      ? images.findIndex((image) => imageIdentity(image) === browseState.frontId)
      : -1;
  const rawFront =
    anchoredIndex >= 0
      ? anchoredIndex
      : normalizedImageIndex(browseState.frontIndex, count);
  const firstReadyIndex = images.findIndex((image) => !image.loading);
  const front =
    images[rawFront]?.loading && firstReadyIndex >= 0 ? firstReadyIndex : rawFront;
  const frontImage = images[front];
  const previewEntries = useMemo(
    () => images.flatMap((image, index) => (image.loading ? [] : [{ image, index }])),
    [images]
  );
  const previewImagesList = useMemo(
    () => previewEntries.map(({ image }) => image),
    [previewEntries]
  );
  const matchedPreviewPosition = previewEntries.findIndex(
    (entry) => entry.index === front
  );
  const activePreviewPosition =
    matchedPreviewPosition >= 0 ? matchedPreviewPosition : 0;
  const activePreviewEntry = previewEntries[activePreviewPosition];
  const activePreviewImage = activePreviewEntry?.image;
  const leftCount = Math.min(
    Math.max(browseState.leftCount, 0),
    Math.max(count - 1, 0)
  );
  const previewDownloadController = useChatPanelMediaDownloadController({
    action: activePreviewImage?.download,
    kind: "image",
    source: activePreviewImage?.src ?? "",
  });

  sharedFlightPhaseRef.current = sharedFlight?.phase ?? null;

  const navigatePreview = useCallback(
    (step: 1 | -1) => {
      // Browsing during the opening flight hands over to the filmstrip at
      // once; the flight would otherwise land on a slide that left. A closing
      // flight is never interrupted.
      if (sharedFlightPhaseRef.current === "opening") {
        sharedFlightIdRef.current += 1;
        sharedAnimationRef.current?.cancel();
        sharedAnimationRef.current = null;
        sharedFlightPhaseRef.current = null;
        setSharedFlight(null);
      }
      if (previewEntries.length === 0) return;
      const currentPos = previewEntries.findIndex((entry) => entry.index === front);
      const basePos = currentPos >= 0 ? currentPos : 0;
      const nextPos = Math.min(Math.max(basePos + step, 0), previewEntries.length - 1);
      const target = previewEntries[nextPos];
      if (target) {
        dispatchBrowse({
          count,
          frontId: imageIdentity(target.image),
          index: target.index,
          type: "align-preview",
        });
      }
    },
    [count, front, previewEntries]
  );

  useEffect(() => {
    if (count !== 1 || !images[0]?.onOpenWhiteboard) {
      setSingleCardNarrow(false);
      return undefined;
    }
    const el = cardsRef.current;
    if (!el || typeof ResizeObserver === "undefined") return undefined;
    const measure = () => {
      const w = el.getBoundingClientRect().width;
      if (w > 0) setSingleCardNarrow(w < 200);
    };
    measure();
    const ro = new ResizeObserver(measure);
    ro.observe(el);
    return () => ro.disconnect();
  }, [count, images]);

  useEffect(() => {
    setCopyState("idle");
    if (copyResetTimerRef.current) {
      copyResetTimerRef.current();
      copyResetTimerRef.current = null;
    }
  }, [front]);

  useEffect(() => {
    if (!previewOpen) return;
    const focusIndex = activePreviewEntry?.index ?? front;
    previewReturnFocusRef.current =
      cardElementsRef.current[focusIndex] ?? previewReturnFocusRef.current;
  }, [activePreviewEntry?.index, front, previewOpen]);

  useEffect(() => {
    if (previewOpen) return;
    previewReturnFocusRef.current?.focus();
  }, [previewOpen]);

  useEffect(
    () => () => {
      for (const [, flight] of activeFlightsRef.current) {
        flight.timer();
        flight.animation.cancel();
      }
      activeFlightsRef.current.clear();
      flipCleanupRef.current?.();
      if (copyResetTimerRef.current) copyResetTimerRef.current();
      sharedAnimationRef.current?.cancel();
      sharedAnimationRef.current = null;
    },
    []
  );

  useLayoutEffect(() => {
    if (!sharedFlight) return undefined;
    // A native surface (the browser pane) still composites above the DOM
    // while the preview waits for it to hide; flying now would slice the
    // image behind it. Hold at the trigger until the preview is revealed.
    if (sharedFlight.phase === "opening" && isNativeSurfaceHiding()) return undefined;
    const layer = sharedLayerRef.current;
    const flightId = sharedFlightIdRef.current;
    const toRect =
      sharedFlight.phase === "opening"
        ? measureActiveFilmstripSlideRect()
        : (sharedFlight.toRect ?? null);
    const toRadius =
      sharedFlight.phase === "opening" ? "0px" : (sharedFlight.toRadius ?? "12px");

    if (!layer || !toRect || typeof layer.animate !== "function") {
      if (sharedFlight.phase === "closing") {
        setPreviewInstantMotion(true);
        setPreviewOpen(false);
      }
      setSharedFlight(null);
      return undefined;
    }

    const duration =
      sharedFlight.phase === "opening"
        ? SHARED_OPEN_DURATION_MS
        : SHARED_CLOSE_DURATION_MS;
    const animation = layer.animate(
      [
        {
          borderRadius: sharedFlight.fromRadius,
          height: `${sharedFlight.fromRect.height}px`,
          left: `${sharedFlight.fromRect.left}px`,
          top: `${sharedFlight.fromRect.top}px`,
          width: `${sharedFlight.fromRect.width}px`,
        },
        {
          borderRadius: toRadius,
          height: `${toRect.height}px`,
          left: `${toRect.left}px`,
          top: `${toRect.top}px`,
          width: `${toRect.width}px`,
        },
      ],
      {
        duration,
        easing: motionEasing.surfaceSmoothOut,
        fill: "forwards",
      }
    );
    sharedAnimationRef.current = animation;
    const settle = () => {
      if (sharedFlightIdRef.current !== flightId) return;
      sharedAnimationRef.current = null;
      if (sharedFlight.phase === "closing") {
        setPreviewInstantMotion(true);
        setPreviewOpen(false);
      }
      setSharedFlight(null);
    };
    animation.addEventListener("finish", settle, { once: true });
    animation.addEventListener("cancel", settle, { once: true });
    return () => {
      if (sharedAnimationRef.current === animation) {
        sharedAnimationRef.current = null;
        animation.cancel();
      }
    };
  }, [sharedFlight, nativeSurfaceHiding]);

  const retireActiveFlights = () => {
    pendingFlightRef.current = null;
    const flights = activeFlightsRef.current;
    for (const [element, flight] of flights) {
      // Delete first: the animation's cancel handler must not be allowed to
      // clean a replacement flight that reuses the same card.
      flights.delete(element);
      flight.timer();
      flight.animation.cancel();
      delete element.dataset.flying;
      element.style.removeProperty("z-index");
    }
  };

  // Throws the outgoing front card onto its side pile, matching the
  // frame-measured reference: it swings well past the fan slot staying fully
  // opaque and on top, then a long soft settle pulls it back into the tight
  // fan position while it slips under the new front.
  useLayoutEffect(() => {
    const pending = pendingFlightRef.current;
    pendingFlightRef.current = null;
    if (!pending) return;
    const { element, fromOpacity, fromTransform, step } = pending;
    if (element.offsetWidth === 0 || typeof element.animate !== "function") return;

    const flights = activeFlightsRef.current;

    // Suppress the slot transition BEFORE reading the settled style — with a
    // transition freshly started, the computed transform still reports the
    // pre-flip value at progress zero.
    element.dataset.flying = "true";
    element.style.zIndex = "6";
    const settledStyle = getComputedStyle(element);
    const to =
      settledStyle.transform === "none" ? "translateX(0px)" : settledStyle.transform;
    const side = step === 1 ? -1 : 1;
    const apex = `translateX(${Math.round(element.offsetWidth * 0.7 * side)}px) rotate(${9 * side}deg) scale(0.96)`;
    const animation = element.animate(
      [
        {
          easing: motionEasing.drawer,
          opacity: fromOpacity,
          transform: fromTransform === "none" ? "translateX(0px)" : fromTransform,
        },
        {
          easing: motionEasing.softInOut,
          offset: 0.4,
          opacity: "1",
          transform: apex,
        },
        { opacity: settledStyle.opacity, transform: to },
      ],
      { duration: FLIGHT_DURATION_MS }
    );
    const timer = uiClock.after(FLIGHT_DURATION_MS * FLIGHT_LAYER_SWAP_AT, () => {
      element.style.removeProperty("z-index");
    });
    const record = { animation, timer };
    flights.set(element, record);
    const settle = () => {
      if (flights.get(element) !== record) return;
      flights.delete(element);
      timer();
      delete element.dataset.flying;
      element.style.removeProperty("z-index");
    };
    animation.addEventListener("finish", settle);
    animation.addEventListener("cancel", settle);
  }, [front]);

  // FLIP pass for expand/collapse: every card is pinned at its captured
  // visual transform, then released so CSS transitions carry it into the new
  // layout while the wrapper height glides between the two footprints.
  useLayoutEffect(() => {
    const flip = pendingFlipRef.current;
    pendingFlipRef.current = null;
    if (!flip) return;
    const wrapper = cardsRef.current;
    if (!wrapper) return;

    flipCleanupRef.current?.();
    const wrapperRect = wrapper.getBoundingClientRect();
    if (wrapperRect.width === 0 && wrapperRect.height === 0) return;
    const wrapperDx = flip.wrapperLeft - wrapperRect.left;
    const wrapperDy = flip.wrapperTop - wrapperRect.top;
    const targetHeight = wrapper.offsetHeight;

    // Cascade order follows deck depth: unfurling leads with the front card,
    // regathering mirrors the path so the deepest cards tuck in first.
    const staggerStep = isExpanded ? FLIP_EXPAND_STAGGER_MS : FLIP_COLLAPSE_STAGGER_MS;
    const maxOrder = stackDepthForSlot("0");
    let longestDelay = 0;

    const pinnedCards: HTMLElement[] = [];
    for (let index = 0; index < count; index += 1) {
      const element = cardElementsRef.current[index];
      const captured = flip.cards.get(index);
      if (!element || !captured || element.offsetWidth === 0) continue;
      const box = layoutBoxOf(element);
      const scale = (captured.scale * captured.box.width) / box.width;
      const dx =
        captured.box.left +
        captured.box.width / 2 +
        captured.x +
        wrapperDx -
        (box.left + box.width / 2);
      const dy =
        captured.box.top +
        captured.box.height / 2 +
        captured.y +
        wrapperDy -
        (box.top + box.height / 2);
      const order = maxOrder - captured.depth;
      const delay = (isExpanded ? order : maxOrder - order) * staggerStep;
      longestDelay = Math.max(longestDelay, delay);
      element.dataset.flip = "true";
      element.style.transform = `translate(${dx}px, ${dy}px) rotate(${captured.rotation}deg) scale(${scale})`;
      element.style.opacity = String(captured.opacity);
      element.style.zIndex = String(10 + captured.depth);
      element.style.transitionDelay = `${delay}ms, ${delay}ms, 0ms`;
      pinnedCards.push(element);
    }

    wrapper.style.height = `${flip.wrapperHeight}px`;
    void wrapper.offsetHeight;
    wrapper.dataset.heightAnimating = "true";

    // The released cards and the wrapper height transition into the new
    // layout; the pass ends when those transitions do.
    let cancelSettle: (() => void) | undefined;
    const cancelRelease = uiClock.frame(() => {
      for (const element of pinnedCards) {
        delete element.dataset.flip;
        element.style.removeProperty("transform");
        element.style.removeProperty("opacity");
      }
      wrapper.style.height = `${targetHeight}px`;
      cancelSettle = afterAnimations(
        wrapper,
        FLIP_DURATION_MS + longestDelay + FLIP_CLEANUP_BUFFER_MS,
        () => flipCleanupRef.current?.()
      );
    });

    flipCleanupRef.current = () => {
      flipCleanupRef.current = null;
      cancelRelease();
      cancelSettle?.();
      for (const element of pinnedCards) {
        delete element.dataset.flip;
        element.style.removeProperty("transform");
        element.style.removeProperty("opacity");
        element.style.removeProperty("z-index");
        element.style.removeProperty("transition-delay");
      }
      delete wrapper.dataset.heightAnimating;
      wrapper.style.removeProperty("height");
    };
  }, [count, isExpanded]);

  if (count === 0) return null;

  const resolvedPreviewTitle = previewTitle ?? messages.chat_image_group_preview();

  // The left button pushes the front card onto the LEFT history pile and
  // reveals the next card; the right button returns it to the RIGHT pile and
  // brings the previous one back. Every card only ever moves one slot in the
  // click's direction, so plain CSS transitions carry the whole rotation.
  const rotate = (step: 1 | -1) => {
    let nextIndex = front;
    for (let tries = 1; tries <= count; tries += 1) {
      const candidate = normalizedImageIndex(front + step * tries, count);
      if (!images[candidate]?.loading) {
        nextIndex = candidate;
        break;
      }
    }
    if (nextIndex === front) return;
    retireActiveFlights();
    const outgoing = cardElementsRef.current[front];
    if (outgoing && !isReducedMotionEnabled()) {
      const style = getComputedStyle(outgoing);
      pendingFlightRef.current = {
        element: outgoing,
        fromOpacity: style.opacity,
        fromTransform: style.transform,
        step,
      };
    }
    dispatchBrowse({
      count,
      frontId: imageIdentity(images[nextIndex]),
      nextIndex,
      step,
      type: "rotate-deck",
    });
  };

  const toggleExpanded = () => {
    const wrapper = cardsRef.current;
    if (wrapper && !isReducedMotionEnabled()) {
      const wrapperRect = wrapper.getBoundingClientRect();
      const cards = new Map<number, CapturedCard>();
      for (let index = 0; index < count; index += 1) {
        const element = cardElementsRef.current[index];
        if (!element) continue;
        const style = getComputedStyle(element);
        // The deck exists on one side of the toggle either way; its slot
        // depth keeps the paint order stable while cards are in flight.
        const slot = stackSlotForDistance(index, front, count, leftCount);
        cards.set(index, {
          box: layoutBoxOf(element),
          depth: stackDepthForSlot(slot),
          opacity: Number(style.opacity),
          ...decomposeTransform(style.transform),
        });
      }
      pendingFlipRef.current = {
        cards,
        wrapperHeight: wrapperRect.height,
        wrapperLeft: wrapperRect.left,
        wrapperTop: wrapperRect.top,
      };
    }
    // The FLIP snapshot above already captured the current animated pose. Stop
    // WAAPI from continuing to own transform/opacity while the layout pass
    // pins and releases that snapshot into the next state.
    retireActiveFlights();
    const next = !isExpanded;
    setExpanded(next);
    onExpandedChange?.(next);
  };

  const copyImage = async (onCopy: () => Promise<boolean | void> | boolean | void) => {
    const success = await copyWithFeedback(async () => {
      const result = await onCopy();
      if (result === false) throw new Error("Could not copy the image.");
    }, messages);
    setCopyState(success ? "copied" : "error");
    if (copyResetTimerRef.current) copyResetTimerRef.current();
    copyResetTimerRef.current = uiClock.after(success ? 1400 : 2000, () =>
      setCopyState("idle")
    );
  };

  const openPreview =
    (index: number) => (event: ReactMouseEvent<HTMLButtonElement>) => {
      const image = images[index];
      if (!image || image.loading) return;
      const trigger = event.currentTarget;
      previewReturnFocusRef.current = trigger;
      dispatchBrowse({
        count,
        frontId: imageIdentity(image),
        index,
        type: "align-preview",
      });
      const instant = event.detail === 0 || isReducedMotionEnabled();
      setPreviewInstantMotion(instant);
      const fromRect = instant ? null : measureElementRect(trigger);
      sharedAnimationRef.current?.cancel();
      sharedAnimationRef.current = null;
      if (!instant && fromRect && typeof trigger.animate === "function") {
        const fromRadius = getComputedStyle(trigger).borderRadius || "12px";
        sharedFlightIdRef.current += 1;
        setSharedFlight({
          alt: image.alt,
          fromRadius,
          fromRect,
          index,
          phase: "opening",
          src: image.src,
        });
      } else {
        setSharedFlight(null);
      }
      setPreviewOpen(true);
    };

  const handlePreviewOpenChange = (nextOpen: boolean) => {
    if (nextOpen) {
      setPreviewOpen(true);
      return;
    }
    if (sharedFlight?.phase === "closing") return;
    sharedAnimationRef.current?.cancel();
    sharedAnimationRef.current = null;

    // Before the preview is revealed it has nothing to fly back from; unmount
    // it without motion, as native-surface-suppression.css does for exits.
    if (isNativeSurfaceHiding()) {
      setPreviewInstantMotion(true);
      setSharedFlight(null);
      setPreviewOpen(false);
      return;
    }

    if (!isReducedMotionEnabled() && !previewInstantMotion) {
      const fromRect = measureActiveFilmstripSlideRect();
      const closeIndex = activePreviewEntry?.index ?? front;
      const targetCard = cardElementsRef.current[closeIndex];
      const toRect = measureElementRect(targetCard ?? null);
      const image = images[closeIndex];
      if (
        fromRect &&
        toRect &&
        targetCard &&
        image &&
        !image.loading &&
        typeof targetCard.animate === "function"
      ) {
        const toRadius = getComputedStyle(targetCard).borderRadius || "12px";
        sharedFlightIdRef.current += 1;
        setSharedFlight({
          alt: image.alt,
          fromRadius: "0px",
          fromRect,
          index: closeIndex,
          phase: "closing",
          src: image.src,
          toRadius,
          toRect,
        });
        return;
      }
    }

    setSharedFlight(null);
    setPreviewOpen(false);
  };

  const singleCopyAction =
    count === 1 && !images[0]?.loading ? images[0]?.onCopy : undefined;
  const singleWhiteboardAction =
    count === 1 && !images[0]?.loading && !images[0]?.uploading
      ? images[0]?.onOpenWhiteboard
      : undefined;
  const frontWhiteboardAction =
    stackable &&
    !isExpanded &&
    frontImage &&
    !frontImage.loading &&
    !frontImage.uploading
      ? frontImage.onOpenWhiteboard
      : undefined;
  const copyButtonLabel =
    copyState === "copied"
      ? messages.chat_share_image_copied_toast()
      : copyState === "error"
        ? messages.media_copy_image_failed_try_again()
        : messages.chat_share_image_copy();
  const copyButtonTitle =
    copyState === "copied"
      ? messages.chat_copied()
      : copyState === "error"
        ? messages.media_copy_failed()
        : messages.chat_share_image_copy();

  return (
    <>
      <figure
        aria-label={messages.chat_image_group_label({ count: String(count) })}
        className={cx("chat-panel-image-group", className)}
        data-align={align}
        data-single={count === 1 ? "true" : undefined}
      >
        {stackable ? (
          <button
            aria-controls={cardsId}
            aria-expanded={isExpanded}
            aria-label={
              isExpanded
                ? messages.chat_image_group_hide()
                : messages.chat_image_group_expand({ count: String(count) })
            }
            className="chat-panel-image-group-toggle"
            {...pressFeedback}
            onClick={toggleExpanded}
            type="button"
          >
            <span aria-hidden className="chat-panel-image-group-toggle-label">
              <span className="chat-panel-image-group-toggle-text" data-label="expand">
                {messages.chat_image_group_expand({ count: String(count) })}
              </span>
              <span className="chat-panel-image-group-toggle-text" data-label="hide">
                {messages.chat_image_group_hide()}
              </span>
            </span>
          </button>
        ) : null}
        <div
          className="chat-panel-image-group-cards"
          data-expanded={isExpanded ? "true" : "false"}
          data-narrow-card={count === 1 && singleCardNarrow ? "true" : undefined}
          data-single={count === 1 ? "true" : undefined}
          data-stackable={stackable ? "true" : undefined}
          id={cardsId}
          ref={cardsRef}
          {...keyboardFocusMotion}
        >
          {images.map((image, index) => {
            const slot = isExpanded
              ? undefined
              : stackSlotForDistance(index, front, count, leftCount);
            if (image.loading) {
              return (
                <div
                  aria-hidden="true"
                  className="chat-panel-image-group-card"
                  data-loading="true"
                  data-stack-pos={slot}
                  key={index}
                  ref={(element) => {
                    cardElementsRef.current[index] = element;
                  }}
                >
                  {image.overlay ?? null}
                </div>
              );
            }
            const interactive = isExpanded || slot === "0";
            // Parked fan cards stay in layout for FLIP, but they must not keep
            // decoded bitmaps (or compositor layers) while opacity is 0.
            const paintsImage = slot !== "hidden-right" && slot !== "hidden-left";
            const sharedHidden = !openingFlightWaiting && sharedFlight?.index === index;
            const showExpandedCardWhiteboard =
              count > 1 &&
              isExpanded &&
              !image.uploading &&
              Boolean(image.onOpenWhiteboard);
            const cardButton = (
              <button
                aria-hidden={interactive ? undefined : true}
                className="chat-panel-image-group-card"
                data-shared-hidden={sharedHidden ? "true" : undefined}
                data-stack-pos={slot}
                inert={interactive ? undefined : true}
                key={showExpandedCardWhiteboard ? undefined : index}
                {...pressFeedback}
                data-media-context-menu={image.onContextMenu ? "true" : undefined}
                draggable={Boolean(image.onDragStart)}
                onDragStart={image.onDragStart}
                onContextMenu={image.onContextMenu}
                onClick={openPreview(index)}
                ref={(element) => {
                  cardElementsRef.current[index] = element;
                }}
                type="button"
              >
                {paintsImage ? (
                  <img
                    alt={image.alt}
                    className="chat-panel-image-group-card-content"
                    decoding="async"
                    /* Single-image cards have aspect-ratio: auto and size to the
                       decoded image; deferring them with loading="lazy" leaves
                       offscreen cards collapsed until scrolled onto. */
                    loading={count > 1 && isExpanded ? "lazy" : "eager"}
                    src={image.src}
                  />
                ) : null}
                {paintsImage && image.overlay ? image.overlay : null}
                {image.uploading ? (
                  <span
                    className="chat-panel-image-group-card-uploading"
                    data-testid="chat-image-uploading"
                  >
                    <LoadingCircleIcon className="size-5 animate-spin" />
                    <span className="sr-only">
                      {messages.ui_ai_uploading_named({ name: image.alt })}
                    </span>
                  </span>
                ) : null}
              </button>
            );
            if (!showExpandedCardWhiteboard) return cardButton;
            return (
              <div className="chat-panel-image-group-card-frame" key={index}>
                {cardButton}
                <button
                  aria-label={messages.image_context_add_to_whiteboard()}
                  className="chat-panel-whiteboard-entry"
                  data-shared-hidden={sharedHidden ? "true" : undefined}
                  data-surface="image"
                  data-testid="chat-media-whiteboard-entry"
                  onClick={(event) => {
                    event.stopPropagation();
                    image.onOpenWhiteboard?.();
                  }}
                  onPointerDown={(event) => event.stopPropagation()}
                  title={messages.image_context_add_to_whiteboard()}
                  type="button"
                >
                  <ShapesPlusXSquareCircleIcon className="chat-panel-whiteboard-entry-icon" />
                  <span className="chat-panel-whiteboard-entry-label">
                    {messages.whiteboard_edit_entry()}
                  </span>
                </button>
              </div>
            );
          })}
          {singleCopyAction || singleWhiteboardAction ? (
            <div
              className={cx(
                "chat-panel-image-toolbar-cluster",
                singleWhiteboardAction && "has-whiteboard-entry"
              )}
              data-shared-hidden={
                !openingFlightWaiting && sharedFlight?.index === 0 ? "true" : undefined
              }
            >
              {singleCopyAction ? (
                <div className="chat-panel-image-toolbar">
                  <button
                    aria-label={copyButtonLabel}
                    className="chat-panel-image-action"
                    {...pressFeedback}
                    onClick={(event) => {
                      event.stopPropagation();
                      void copyImage(singleCopyAction);
                    }}
                    onPointerDown={(event) => event.stopPropagation()}
                    title={copyButtonTitle}
                    type="button"
                  >
                    <CopyStateIcon copied={copyState === "copied"} />
                  </button>
                  <span aria-live="polite" className="sr-only">
                    {copyState === "copied"
                      ? messages.media_image_copied_feedback()
                      : copyState === "error"
                        ? messages.media_image_copy_error()
                        : ""}
                  </span>
                </div>
              ) : null}
              {singleWhiteboardAction ? (
                <button
                  aria-label={messages.image_context_add_to_whiteboard()}
                  className="chat-panel-whiteboard-entry"
                  data-surface="image"
                  data-testid="chat-media-whiteboard-entry"
                  onClick={(event) => {
                    event.stopPropagation();
                    singleWhiteboardAction();
                  }}
                  onPointerDown={(event) => event.stopPropagation()}
                  title={messages.image_context_add_to_whiteboard()}
                  type="button"
                >
                  <ShapesPlusXSquareCircleIcon className="chat-panel-whiteboard-entry-icon" />
                  <span className="chat-panel-whiteboard-entry-label">
                    {messages.whiteboard_edit_entry()}
                  </span>
                </button>
              ) : null}
            </div>
          ) : null}
          {frontWhiteboardAction ? (
            <button
              aria-label={messages.image_context_add_to_whiteboard()}
              className="chat-panel-whiteboard-entry chat-panel-whiteboard-entry-stacked"
              data-shared-hidden={
                !openingFlightWaiting && sharedFlight?.index === front
                  ? "true"
                  : undefined
              }
              data-surface="image"
              data-testid="chat-media-whiteboard-entry"
              onClick={(event) => {
                event.stopPropagation();
                frontWhiteboardAction();
              }}
              onPointerDown={(event) => event.stopPropagation()}
              title={messages.image_context_add_to_whiteboard()}
              type="button"
            >
              <ShapesPlusXSquareCircleIcon className="chat-panel-whiteboard-entry-icon" />
              <span className="chat-panel-whiteboard-entry-label">
                {messages.whiteboard_edit_entry()}
              </span>
            </button>
          ) : null}
          {stackable && !isExpanded ? (
            <>
              <button
                aria-label={messages.chat_image_group_next()}
                className="chat-panel-image-group-advance"
                data-side="start"
                {...pressFeedback}
                onClick={() => rotate(1)}
                type="button"
              >
                <ChevronLeftSmallIcon className="size-2xl" />
              </button>
              <button
                aria-label={messages.chat_image_group_previous()}
                className="chat-panel-image-group-advance"
                data-side="end"
                {...pressFeedback}
                onClick={() => rotate(-1)}
                type="button"
              >
                <ChevronRightSmallIcon className="size-2xl" />
              </button>
            </>
          ) : null}
        </div>
        <span aria-live="polite" className="sr-only">
          {stackable && !isExpanded && frontImage
            ? messages.chat_image_group_position({
                alt: frontImage.alt,
                count: String(count),
                position: String(front + 1),
              })
            : ""}
        </span>
      </figure>
      {previewOpen && previewImagesList.length > 0 ? (
        <ChatPanelMediaPreview
          actions={
            activePreviewImage?.onOpenWhiteboard ||
            activePreviewImage?.onCopy ||
            activePreviewImage?.download ? (
              <>
                {activePreviewImage.onOpenWhiteboard ? (
                  <button
                    aria-label={messages.image_context_add_to_whiteboard()}
                    className="chat-panel-media-preview-whiteboard"
                    data-testid="chat-media-preview-whiteboard"
                    {...pressFeedback}
                    onClick={() => {
                      const openWb = activePreviewImage.onOpenWhiteboard;
                      setSharedFlight(null);
                      setPreviewInstantMotion(true);
                      setPreviewOpen(false);
                      openWb?.();
                    }}
                    title={messages.image_context_add_to_whiteboard()}
                    type="button"
                  >
                    <ShapesPlusXSquareCircleIcon className="size-4 shrink-0" />
                    <span>{messages.whiteboard_edit_entry()}</span>
                  </button>
                ) : null}
                {activePreviewImage.onCopy ? (
                  <button
                    aria-label={copyButtonLabel}
                    className="chat-panel-media-preview-action"
                    {...pressFeedback}
                    onClick={() => void copyImage(activePreviewImage.onCopy!)}
                    title={copyButtonTitle}
                    type="button"
                  >
                    <CopyStateIcon copied={copyState === "copied"} />
                  </button>
                ) : null}
                {activePreviewImage.download ? (
                  <ChatPanelMediaDownloadControl
                    buttonClassName="chat-panel-media-preview-action"
                    controller={previewDownloadController}
                    icon={<DownloadIcon className="size-3.5" />}
                    kind="image"
                  />
                ) : null}
              </>
            ) : undefined
          }
          instantMotion={previewInstantMotion}
          isOpen={previewOpen}
          onOpenChange={handlePreviewOpenChange}
          returnFocusRef={previewReturnFocusRef}
          sharedElementTransition={sharedFlight?.phase ?? null}
          title={resolvedPreviewTitle}
          variant="filmstrip"
        >
          <ChatPanelImageFilmstrip
            images={previewImagesList}
            index={activePreviewPosition}
            onNavigate={navigatePreview}
          />
        </ChatPanelMediaPreview>
      ) : null}
      {sharedFlight && !openingFlightWaiting && typeof document !== "undefined"
        ? createPortal(
            <div
              aria-hidden="true"
              className="chat-panel-image-group-shared-flight"
              data-phase={sharedFlight.phase}
              ref={sharedLayerRef}
              style={{
                borderRadius: sharedFlight.fromRadius,
                height: `${sharedFlight.fromRect.height}px`,
                left: `${sharedFlight.fromRect.left}px`,
                top: `${sharedFlight.fromRect.top}px`,
                width: `${sharedFlight.fromRect.width}px`,
              }}
            >
              <img
                alt={sharedFlight.alt}
                className="chat-panel-image-group-shared-flight-image"
                draggable={false}
                src={sharedFlight.src}
              />
            </div>,
            document.body
          )
        : null}
    </>
  );
};
