/* oxlint-disable jsx-a11y/prefer-tag-over-role */
import { formatNumber } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  type CSSProperties,
  type KeyboardEvent,
  type MouseEventHandler,
  type ReactNode,
  type SyntheticEvent,
  type UIEvent,
  useCallback,
  useEffect,
  useRef,
  useState,
} from "react";
import { Button, ButtonGroup } from "../Button";
import { ChevronLeftSmallIcon, ChevronRightSmallIcon } from "../icons";
import { ScrollArea } from "../scroll-area";
import { Slider } from "../slider";
import { useSingleSlider } from "../slider/useSingleSlider";
import { cx } from "../utils";
import { formatMediaFileSize } from "./ChatPanelMediaDownload";
import { ChatPanelMediaPreview } from "./ChatPanelMediaPreview";
import { ChatPanelPreviewCard } from "./ChatPanelPreviewCard";
import { imageDifference, type ImageDifference } from "./imageDifference";

export interface ChatPanelImageCompareImage {
  alt: string;
  /** In bytes. */
  fileSize?: number;
  /** Full-resolution loader for modal display when `src` is a thumbnail. Omit to fall back to `read`; pass `undefined` when `src` is already original. */
  loadFullImage?: ((signal?: AbortSignal) => Promise<Blob>) | undefined;
  onContextMenu?: MouseEventHandler<HTMLImageElement>;
  /** The image's bytes, for the pixel difference. `src` loads again when absent. */
  read?: (signal?: AbortSignal) => Promise<Blob>;
  src: string;
}

export type ChatPanelImageCompareMode =
  | "side-by-side"
  | "swipe"
  | "onion-skin"
  | "difference";

/** The before and after pictures of one visual change. */
export interface ChatPanelImageComparison {
  after: ChatPanelImageCompareImage;
  before: ChatPanelImageCompareImage;
  /** What the card and the viewer are headed with: the file or the screen the two images show. */
  title?: string;
}

export interface ChatPanelImageCompareProps extends ChatPanelImageComparison {
  className?: string;
  defaultMode?: ChatPanelImageCompareMode;
}

export interface ChatPanelImageComparisonsProps {
  /** For each card. */
  className?: string;
  /** In the order of the message. An `id` stays with its comparison while the message stays. */
  comparisons: (ChatPanelImageComparison & { id: string })[];
  defaultMode?: ChatPanelImageCompareMode;
}

type CompareRole = "before" | "after";
type CompareZoom = "fit" | "100" | "200";
type Size = { height: number; width: number };
type NaturalSizes = Partial<Record<CompareRole, Size>>;

/** Larger images are compared at a reduced size, which keeps the pass short and the share of changed pixels close. */
const maxComparedPixels = 4_000_000;
const swipeKeyStep = 2;
const swipeKeyLargeStep = 10;
/** A picture's label gives way while the divider is this near the label's edge of the picture, in percent. */
const swipeChipEdge = 16;
/** Where the card's picture changes from before to after, in percent of its width. */
const coverSplit = 50;
const paneViewportClassName = "chat-panel-image-compare-pane-viewport";

/**
 * The before and after pictures of one visual change, as a card in the message: its picture is
 * before on the left half and after on the right half, and nothing in it moves. Opening the card
 * shows the change four ways: side by side, under a divider the reader drags, blended, and as the
 * pixels that differ.
 */
export const ChatPanelImageCompare = ({
  className,
  defaultMode,
  ...comparison
}: ChatPanelImageCompareProps) => (
  <ChatPanelImageComparisons
    comparisons={[{ ...comparison, id: "only" }]}
    {...(className === undefined ? {} : { className })}
    {...(defaultMode === undefined ? {} : { defaultMode })}
  />
);

/**
 * The visual changes of one message, each as a card. The cards open one viewer: in it the reader
 * goes from one change to the next, and the way of comparing and the zoom stay as they chose.
 */
export const ChatPanelImageComparisons = ({
  className,
  comparisons,
  defaultMode = "side-by-side",
}: ChatPanelImageComparisonsProps) => {
  const messages = useCommaMessages();
  const [open, setOpen] = useState(false);
  const [shownId, setShownId] = useState<string>();
  const [mode, setMode] = useState(defaultMode);
  const [zoom, setZoom] = useState<CompareZoom>("fit");
  const [swipe, setSwipe] = useState(50);
  const [sizes, setSizes] = useState<Record<string, NaturalSizes>>({});

  const noteSize = useCallback(
    (id: string) =>
      (role: CompareRole) =>
      (event: SyntheticEvent<HTMLImageElement>) => {
        const { naturalHeight: height, naturalWidth: width } = event.currentTarget;
        if (!width || !height) return;
        setSizes((current) =>
          current[id]?.[role]?.width === width && current[id]?.[role]?.height === height
            ? current
            : { ...current, [id]: { ...current[id], [role]: { height, width } } }
        );
      },
    []
  );

  const count = comparisons.length;
  // The comparison that showed last stays in the viewer while it closes. One that left the
  // message gives its place to the first.
  const shownIndex = Math.max(
    0,
    comparisons.findIndex(({ id }) => id === shownId)
  );
  const shown = comparisons[shownIndex];
  const step = useCallback(
    (by: number) => {
      const next = comparisons[(shownIndex + by + count) % count];
      if (next) setShownId(next.id);
    },
    [comparisons, count, shownIndex]
  );

  // The arrow keys go to the next comparison, except where they already do something: on the
  // divider and the opacity slider, and in a pane that scrolls sideways.
  useEffect(() => {
    if (!open || count < 2) return;
    const handleKeyDown = (event: globalThis.KeyboardEvent) => {
      if (event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey)
        return;
      if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
      if (event.target instanceof Element) {
        if (event.target.closest('[role="slider"]')) return;
        const pane = event.target.closest(`.${paneViewportClassName}`);
        if (pane && pane.scrollWidth > pane.clientWidth) return;
      }
      event.preventDefault();
      step(event.key === "ArrowLeft" ? -1 : 1);
    };
    document.addEventListener("keydown", handleKeyDown);
    return () => document.removeEventListener("keydown", handleKeyDown);
  }, [count, open, step]);

  if (!shown) return null;
  const shownTitle = shown.title ?? messages.chat_image_compare_title();

  return (
    <>
      {comparisons.map(({ after, before, id, title }) => {
        const pairSizes = sizes[id] ?? {};
        const natural = unionSize(pairSizes);
        return (
          <ChatPanelPreviewCard
            action={{
              label: messages.chat_image_compare_action(),
              name: messages.chat_image_compare_open({
                title: title ?? `${before.alt}, ${after.alt}`,
              }),
            }}
            className={cx("chat-panel-image-compare", className)}
            key={id}
            onOpen={() => {
              setShownId(id);
              setOpen(true);
            }}
            subtitle={pairFacts(pairSizes, before.fileSize, after.fileSize)}
            title={title ?? messages.chat_image_compare_title()}
          >
            <div
              className="chat-panel-image-compare-preview"
              style={naturalSizeStyle(natural)}
            >
              <div
                className="chat-panel-image-compare-frame"
                data-swipe="true"
                data-zoom="fit"
                style={swipeStyle(coverSplit)}
              >
                {(["before", "after"] as const).map((role) => (
                  <CompareLayer
                    image={role === "before" ? before : after}
                    key={role}
                    natural={natural}
                    onLoad={noteSize(id)(role)}
                    role={role}
                    size={pairSizes[role]}
                  />
                ))}
                <SwipeChips position={coverSplit} />
                <span className="chat-panel-image-compare-split" />
              </div>
            </div>
          </ChatPanelPreviewCard>
        );
      })}
      <ChatPanelMediaPreview
        isOpen={open}
        onOpenChange={setOpen}
        title={shownTitle}
        variant="filmstrip"
      >
        <CompareViewer
          after={shown.after}
          before={shown.before}
          comparisonId={shown.id}
          count={count}
          isOpen={open}
          mode={mode}
          onLoad={noteSize(shown.id)}
          onModeChange={setMode}
          onStep={step}
          onSwipeChange={setSwipe}
          onZoomChange={setZoom}
          position={shownIndex + 1}
          sizes={sizes[shown.id] ?? {}}
          swipe={swipe}
          title={shownTitle}
          zoom={zoom}
        />
      </ChatPanelMediaPreview>
    </>
  );
};

/** One picture of the pair, from the top left corner of the area that holds both. */
const CompareLayer = ({
  image,
  natural,
  onError,
  onLoad,
  role,
  size,
  style,
}: {
  image: ChatPanelImageCompareImage;
  natural: Size | undefined;
  onError?: (() => void) | undefined;
  onLoad: (event: SyntheticEvent<HTMLImageElement>) => void;
  role: CompareRole;
  size: Size | undefined;
  style?: CSSProperties | undefined;
}) => (
  <div className="chat-panel-image-compare-layer" data-role={role} style={style}>
    {/* oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- The displayed image owns its context menu. */}
    <img
      alt={image.alt}
      data-media-context-menu={image.onContextMenu ? "true" : undefined}
      draggable={false}
      onContextMenu={image.onContextMenu}
      onError={onError}
      onLoad={onLoad}
      src={image.src}
      style={
        size && natural
          ? {
              height: shareOf(size.height, natural.height),
              width: shareOf(size.width, natural.width),
            }
          : undefined
      }
    />
  </div>
);

/** Which picture it is, then its pixel size and file size. */
const CompareCaption = ({
  fileSize,
  role,
  size,
}: {
  fileSize: number | undefined;
  role: CompareRole;
  size: Size | undefined;
}) => {
  const messages = useCommaMessages();
  const facts = imageFacts(size, fileSize);
  return (
    <span className="chat-panel-image-compare-caption" data-role={role}>
      <span className="chat-panel-image-compare-role">
        {role === "before"
          ? messages.chat_image_compare_before()
          : messages.chat_image_compare_after()}
      </span>
      {facts ? <span className="chat-panel-image-compare-facts">{facts}</span> : null}
    </span>
  );
};

/** Which of the message's comparisons shows, and the way to the one before it and the one after it. */
const ComparePager = ({
  count,
  onStep,
  position,
  title,
}: {
  count: number;
  onStep: (by: number) => void;
  position: number;
  title: string;
}) => {
  const messages = useCommaMessages();
  return (
    <div className="chat-panel-image-compare-pager">
      <Button
        aria-label={messages.chat_image_compare_previous()}
        hierarchy="tertiary-gray"
        iconLeading={<ChevronLeftSmallIcon />}
        iconOnly
        onPress={() => onStep(-1)}
        size="small"
      />
      <span aria-hidden="true" className="chat-panel-image-compare-position">
        {position} / {count}
      </span>
      <Button
        aria-label={messages.chat_image_compare_next()}
        hierarchy="tertiary-gray"
        iconLeading={<ChevronRightSmallIcon />}
        iconOnly
        onPress={() => onStep(1)}
        size="small"
      />
      <output aria-live="polite" className="sr-only">
        {messages.chat_image_compare_position({ count, position, title })}
      </output>
    </div>
  );
};

const CompareViewer = ({
  after,
  before,
  comparisonId,
  count,
  isOpen,
  mode,
  onLoad,
  onModeChange,
  onStep,
  onSwipeChange,
  onZoomChange,
  position,
  sizes,
  swipe,
  title,
  zoom,
}: {
  after: ChatPanelImageCompareImage;
  before: ChatPanelImageCompareImage;
  /** How many comparisons the message has, and which of them this one is, from 1. */
  count: number;
  comparisonId: string;
  isOpen: boolean;
  mode: ChatPanelImageCompareMode;
  onLoad: (role: CompareRole) => (event: SyntheticEvent<HTMLImageElement>) => void;
  onModeChange: (mode: ChatPanelImageCompareMode) => void;
  onStep: (by: number) => void;
  onSwipeChange: (position: number) => void;
  onZoomChange: (zoom: CompareZoom) => void;
  position: number;
  sizes: NaturalSizes;
  swipe: number;
  title: string;
  zoom: CompareZoom;
}) => {
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const [opacity, setOpacity] = useState(50);
  const panes = useRef<Partial<Record<CompareRole, HTMLDivElement | null>>>({});
  const loadSharedBlob = useSharedCompareBlobs(before.src, after.src, isOpen);
  const { fullUrls, onFullImageError } = useCompareFullImages(
    before,
    after,
    isOpen,
    loadSharedBlob
  );
  const difference = useImageDifference(
    before,
    after,
    mode === "difference",
    loadSharedBlob
  );

  // Side by side, the two panes show the same part of their pictures: the pane the reader
  // scrolls moves by the browser, and the other one follows it.
  const follow = (role: CompareRole) => (event: UIEvent<HTMLDivElement>) => {
    const peer = panes.current[role === "before" ? "after" : "before"];
    if (!peer) return;
    const { scrollLeft, scrollTop } = event.currentTarget;
    if (peer.scrollLeft !== scrollLeft) peer.scrollLeft = scrollLeft;
    if (peer.scrollTop !== scrollTop) peer.scrollTop = scrollTop;
  };

  // Every frame is the area that holds both pictures, so the panes scroll over the same range
  // and a picture keeps its place from one mode to the next. The style sheet sizes a frame
  // that fits its pane; at a set zoom the frame has that share of the natural size.
  const natural = unionSize(sizes);
  const frameProps = {
    "data-zoom": zoom === "fit" ? "fit" : "set",
    style:
      natural && zoom !== "fit"
        ? {
            height: Math.round((natural.height * Number(zoom)) / 100),
            width: Math.round((natural.width * Number(zoom)) / 100),
          }
        : undefined,
  };
  const layer = (role: CompareRole, style?: CSSProperties) => {
    const baseImage = role === "before" ? before : after;
    const upgradedSrc = fullUrls.get(baseImage.src);
    return (
      <CompareLayer
        image={upgradedSrc ? { ...baseImage, src: upgradedSrc } : baseImage}
        natural={natural}
        onError={() => onFullImageError(baseImage.src)}
        onLoad={onLoad(role)}
        role={role}
        size={sizes[role]}
        style={style}
      />
    );
  };
  const caption = (role: CompareRole) => (
    <CompareCaption
      fileSize={(role === "before" ? before : after).fileSize}
      role={role}
      size={sizes[role]}
    />
  );
  const pane = (children: ReactNode, role?: CompareRole) => (
    <ScrollArea
      className="chat-panel-image-compare-pane"
      contentClassName="chat-panel-image-compare-pane-content"
      edgeEffect="none"
      orientation="both"
      viewportClassName={paneViewportClassName}
      {...(role
        ? {
            onScroll: follow(role),
            ref: (viewport: HTMLDivElement | null) => {
              panes.current[role] = viewport;
            },
          }
        : {})}
    >
      {children}
    </ScrollArea>
  );

  return (
    // The preview's ground is dark in every theme, and what lies on it has the dark theme's colours.
    <div className="chat-panel-image-compare-viewer" data-theme="Dark mode">
      <header
        className="chat-panel-image-compare-header"
        data-paged={count > 1 ? "true" : undefined}
      >
        <h2 className="chat-panel-image-compare-title">{title}</h2>
        {count > 1 ? (
          <ComparePager
            count={count}
            onStep={onStep}
            position={position}
            title={title}
          />
        ) : null}
      </header>
      {/* Another comparison starts from its top left corner, with none of the last one's pictures. */}
      <div
        className="chat-panel-image-compare-stage"
        data-mode={mode}
        key={comparisonId}
        data-zoom={frameProps["data-zoom"]}
        style={
          {
            ...naturalSizeStyle(natural),
            ...(zoom === "fit"
              ? {}
              : { "--chat-panel-image-compare-zoom": Number(zoom) / 100 }),
          } as CSSProperties
        }
      >
        {mode === "side-by-side" ? (
          (["before", "after"] as const).map((role) => (
            <figure className="chat-panel-image-compare-view" key={role}>
              {pane(
                <div className="chat-panel-image-compare-frame" {...frameProps}>
                  {layer(role)}
                </div>,
                role
              )}
              <figcaption className="chat-panel-image-compare-legend">
                {caption(role)}
              </figcaption>
            </figure>
          ))
        ) : (
          <figure className="chat-panel-image-compare-view">
            {pane(
              mode === "swipe" ? (
                <SwipeFrame
                  onPositionChange={onSwipeChange}
                  position={swipe}
                  {...frameProps}
                >
                  {layer("before")}
                  {layer("after")}
                </SwipeFrame>
              ) : (
                <div className="chat-panel-image-compare-frame" {...frameProps}>
                  {mode === "onion-skin" ? layer("before") : null}
                  {layer(
                    "after",
                    mode === "onion-skin" ? { opacity: opacity / 100 } : {}
                  )}
                  {mode === "difference" && difference.status === "ready" ? (
                    <DifferenceOverlay difference={difference.difference} />
                  ) : null}
                </div>
              )
            )}
            <figcaption className="chat-panel-image-compare-legend">
              {caption("before")}
              {mode === "onion-skin" ? (
                <div className="chat-panel-image-compare-control">
                  <Slider
                    ariaLabel={messages.chat_image_compare_onion_opacity()}
                    onValueChange={setOpacity}
                    value={opacity}
                  />
                </div>
              ) : mode === "difference" ? (
                <span aria-live="polite" className="chat-panel-image-compare-summary">
                  {difference.status === "loading"
                    ? messages.chat_image_compare_difference_loading()
                    : difference.status === "unavailable"
                      ? messages.chat_image_compare_difference_unavailable()
                      : difference.difference.changedPixels === 0
                        ? messages.chat_image_compare_no_difference()
                        : messages.chat_image_compare_pixels_changed({
                            percent: formatNumber(
                              difference.difference.changedPixels /
                                difference.difference.totalPixels,
                              locale,
                              { maximumFractionDigits: 1, style: "percent" }
                            ),
                          })}
                </span>
              ) : null}
              {caption("after")}
            </figcaption>
          </figure>
        )}
      </div>
      <div className="chat-panel-image-compare-toolbar">
        <ButtonGroup
          aria-label={messages.chat_image_compare_mode_label()}
          items={[
            {
              id: "side-by-side",
              label: messages.chat_image_compare_mode_side_by_side(),
            },
            { id: "swipe", label: messages.chat_image_compare_mode_swipe() },
            {
              id: "onion-skin",
              label: messages.chat_image_compare_mode_onion_skin(),
            },
            {
              id: "difference",
              label: messages.chat_image_compare_mode_difference(),
            },
          ]}
          onChange={(id) => onModeChange(id as ChatPanelImageCompareMode)}
          size="medium"
          value={mode}
          variant="segmented"
        />
        <ButtonGroup
          aria-label={messages.chat_image_compare_zoom_label()}
          items={[
            { id: "fit", label: messages.chat_image_compare_zoom_fit() },
            { id: "100", label: "100%" },
            { id: "200", label: "200%" },
          ]}
          onChange={(id) => onZoomChange(id as CompareZoom)}
          size="medium"
          value={zoom}
          variant="segmented"
        />
      </div>
    </div>
  );
};

/** Which picture each side of the divider is. A label gives way when the divider comes to its corner. */
const SwipeChips = ({ position }: { position: number }) => {
  const messages = useCommaMessages();
  return (["before", "after"] as const).map((role) => (
    <span
      aria-hidden="true"
      className="chat-panel-image-compare-chip"
      data-covered={
        (role === "before" ? position < swipeChipEdge : position > 100 - swipeChipEdge)
          ? "true"
          : undefined
      }
      data-role={role}
      key={role}
    >
      {role === "before"
        ? messages.chat_image_compare_before()
        : messages.chat_image_compare_after()}
    </span>
  ));
};

const swipeStyle = (position: number, style?: CSSProperties) =>
  ({ ...style, "--chat-panel-image-compare-swipe": `${position}%` }) as CSSProperties;

/**
 * Before shows left of the divider and after right of it. The reader drags the divider, and a
 * press anywhere on the picture brings the divider there.
 */
const SwipeFrame = ({
  children,
  "data-zoom": zoom,
  onPositionChange,
  position,
  style,
}: {
  children: ReactNode;
  "data-zoom": string;
  onPositionChange: (position: number) => void;
  position: number;
  style?: CSSProperties | undefined;
}) => {
  const messages = useCommaMessages();
  const {
    trackRef,
    handlePointerMove,
    handlePointerUp,
    handleThumbPointerDown,
    handleTrackPointerDown,
  } = useSingleSlider({
    defaultValue: 50,
    max: 100,
    min: 0,
    onValueChange: onPositionChange,
    step: 0.1,
    value: position,
  });
  const handleKeyDown = (event: KeyboardEvent<HTMLButtonElement>) => {
    const step = event.shiftKey ? swipeKeyLargeStep : swipeKeyStep;
    const next =
      event.key === "ArrowLeft" || event.key === "ArrowDown"
        ? position - step
        : event.key === "ArrowRight" || event.key === "ArrowUp"
          ? position + step
          : event.key === "Home"
            ? 0
            : event.key === "End"
              ? 100
              : undefined;
    if (next === undefined) return;
    event.preventDefault();
    onPositionChange(Math.min(100, Math.max(0, next)));
  };

  return (
    // oxlint-disable-next-line jsx-a11y/no-static-element-interactions, jsx-a11y/click-events-have-key-events -- The divider in it is the control; the frame is where the pointer moves it.
    <div
      className="chat-panel-image-compare-frame"
      data-grab="true"
      data-swipe="true"
      data-zoom={zoom}
      onPointerDown={handleTrackPointerDown}
      onPointerMove={handlePointerMove}
      onPointerUp={handlePointerUp}
      ref={trackRef}
      style={swipeStyle(position, style)}
    >
      {children}
      <SwipeChips position={position} />
      <button
        aria-label={messages.chat_image_compare_swipe_handle()}
        aria-orientation="horizontal"
        aria-valuemax={100}
        aria-valuemin={0}
        aria-valuenow={Math.round(position)}
        className="chat-panel-image-compare-divider"
        onKeyDown={handleKeyDown}
        onPointerDown={handleThumbPointerDown}
        role="slider"
        type="button"
      >
        <span className="chat-panel-image-compare-knob">
          <ChevronLeftSmallIcon className="size-xl" />
          <ChevronRightSmallIcon className="size-xl" />
        </span>
      </button>
    </div>
  );
};

/** The changed pixels in the accent colour, and a dashed box around each place they lie. */
const DifferenceOverlay = ({ difference }: { difference: ImageDifference }) => {
  const maskRef = useRef<HTMLCanvasElement>(null);
  useEffect(() => {
    const mask = maskRef.current;
    const context = mask?.getContext("2d");
    if (!mask || !context) return;
    context.globalCompositeOperation = "source-over";
    context.putImageData(
      new ImageData(difference.mask, difference.width, difference.height),
      0,
      0
    );
    // The mask says where; the colour comes from the style sheet.
    context.globalCompositeOperation = "source-in";
    context.fillStyle = getComputedStyle(mask).color;
    context.fillRect(0, 0, difference.width, difference.height);
  }, [difference]);

  return (
    <>
      <canvas
        aria-hidden="true"
        className="chat-panel-image-compare-mask"
        height={difference.height}
        ref={maskRef}
        width={difference.width}
      />
      {difference.regions.map((region) => (
        <span
          aria-hidden="true"
          className="chat-panel-image-compare-region"
          key={`${region.x}:${region.y}:${region.width}:${region.height}`}
          style={{
            height: shareOf(region.height, difference.height),
            left: shareOf(region.x, difference.width),
            top: shareOf(region.y, difference.height),
            width: shareOf(region.width, difference.width),
          }}
        />
      ))}
    </>
  );
};

type DifferenceState =
  | { status: "loading" }
  | { difference: ImageDifference; status: "ready" }
  | { status: "unavailable" };

const differenceLoading: DifferenceState = { status: "loading" };

type SharedBlobLoader = (
  image: ChatPanelImageCompareImage,
  loader: (signal?: AbortSignal) => Promise<Blob>,
  signal?: AbortSignal
) => Promise<Blob>;

/** Shares in-flight and resolved full-image blob reads between modal display and pixel difference. */
function useSharedCompareBlobs(
  beforeSrc: string,
  afterSrc: string,
  isOpen: boolean
): SharedBlobLoader {
  const cacheRef = useRef(
    new Map<string, { controller: AbortController; promise: Promise<Blob> }>()
  );

  useEffect(() => {
    if (!isOpen) {
      for (const entry of cacheRef.current.values()) entry.controller.abort();
      cacheRef.current.clear();
      return;
    }
    const activeSrcs = new Set([beforeSrc, afterSrc]);
    for (const [src, entry] of cacheRef.current) {
      if (!activeSrcs.has(src)) {
        entry.controller.abort();
        cacheRef.current.delete(src);
      }
    }
  }, [afterSrc, beforeSrc, isOpen]);

  useEffect(
    () => () => {
      for (const entry of cacheRef.current.values()) entry.controller.abort();
      cacheRef.current.clear();
    },
    []
  );

  return useCallback((image, loader, signal) => {
    if (signal?.aborted) {
      return Promise.reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
    }
    let entry = cacheRef.current.get(image.src);
    if (!entry) {
      const controller = new AbortController();
      const promise = loader(controller.signal).catch((error) => {
        if (cacheRef.current.get(image.src)?.promise === promise) {
          cacheRef.current.delete(image.src);
        }
        throw error;
      });
      entry = { controller, promise };
      cacheRef.current.set(image.src, entry);
    }
    if (!signal) return entry.promise;
    const sharedPromise = entry.promise;
    return new Promise<Blob>((resolve, reject) => {
      const onAbort = () =>
        reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
      signal.addEventListener("abort", onAbort, { once: true });
      void sharedPromise.then(
        (blob) => {
          signal.removeEventListener("abort", onAbort);
          resolve(blob);
        },
        (error) => {
          signal.removeEventListener("abort", onAbort);
          reject(error);
        }
      );
    });
  }, []);
}

/** Loads full-resolution original bytes on demand while the compare modal is open. */
function useCompareFullImages(
  before: ChatPanelImageCompareImage,
  after: ChatPanelImageCompareImage,
  isOpen: boolean,
  loadSharedBlob: SharedBlobLoader
) {
  const [fullUrls, setFullUrls] = useState<ReadonlyMap<string, string>>(
    () => new Map()
  );
  const fullUrlsRef = useRef(new Map<string, string>());
  const failedSrcsRef = useRef(new Set<string>());
  const beforeDisplayLoader =
    "loadFullImage" in before ? before.loadFullImage : before.read;
  const afterDisplayLoader =
    "loadFullImage" in after ? after.loadFullImage : after.read;
  const imagesRef = useRef({
    after,
    afterLoader: afterDisplayLoader,
    before,
    beforeLoader: beforeDisplayLoader,
  });
  imagesRef.current = {
    after,
    afterLoader: afterDisplayLoader,
    before,
    beforeLoader: beforeDisplayLoader,
  };

  const beforeSrc = before.src;
  const afterSrc = after.src;
  const hasBeforeLoader = beforeDisplayLoader !== undefined;
  const hasAfterLoader = afterDisplayLoader !== undefined;

  useEffect(() => {
    if (!isOpen) {
      if (fullUrlsRef.current.size > 0) {
        for (const url of fullUrlsRef.current.values()) URL.revokeObjectURL(url);
        fullUrlsRef.current.clear();
        setFullUrls(new Map());
      }
      failedSrcsRef.current.clear();
      return undefined;
    }

    const activeSrcs = new Set([beforeSrc, afterSrc]);
    let pruned = false;
    for (const [src, url] of fullUrlsRef.current) {
      if (!activeSrcs.has(src)) {
        URL.revokeObjectURL(url);
        fullUrlsRef.current.delete(src);
        pruned = true;
      }
    }
    for (const src of failedSrcsRef.current) {
      if (!activeSrcs.has(src)) failedSrcsRef.current.delete(src);
    }
    if (pruned) setFullUrls(new Map(fullUrlsRef.current));

    const controller = new AbortController();
    const loadRole = (
      image: ChatPanelImageCompareImage,
      reader: ((signal?: AbortSignal) => Promise<Blob>) | undefined
    ) => {
      const { src } = image;
      if (
        !src ||
        !reader ||
        fullUrlsRef.current.has(src) ||
        failedSrcsRef.current.has(src)
      ) {
        return;
      }
      void loadSharedBlob(image, reader, controller.signal).then(
        (blob) => {
          if (controller.signal.aborted || !blob) return;
          const objectUrl = URL.createObjectURL(blob);
          if (fullUrlsRef.current.has(src)) {
            URL.revokeObjectURL(objectUrl);
            return;
          }
          fullUrlsRef.current.set(src, objectUrl);
          setFullUrls(new Map(fullUrlsRef.current));
        },
        () => undefined
      );
    };

    if (hasBeforeLoader) {
      loadRole(imagesRef.current.before, imagesRef.current.beforeLoader);
    }
    if (hasAfterLoader) {
      loadRole(imagesRef.current.after, imagesRef.current.afterLoader);
    }

    return () => {
      controller.abort();
    };
  }, [afterSrc, beforeSrc, hasAfterLoader, hasBeforeLoader, isOpen, loadSharedBlob]);

  useEffect(
    () => () => {
      for (const url of fullUrlsRef.current.values()) URL.revokeObjectURL(url);
      fullUrlsRef.current.clear();
      failedSrcsRef.current.clear();
    },
    []
  );

  const onFullImageError = useCallback((src: string) => {
    const failedUrl = fullUrlsRef.current.get(src);
    if (!failedUrl) return;
    URL.revokeObjectURL(failedUrl);
    fullUrlsRef.current.delete(src);
    failedSrcsRef.current.add(src);
    setFullUrls(new Map(fullUrlsRef.current));
  }, []);

  return { fullUrls, onFullImageError };
}

/** Compares the two images' pixels the first time the reader asks for the difference. */
function useImageDifference(
  before: ChatPanelImageCompareImage,
  after: ChatPanelImageCompareImage,
  enabled: boolean,
  loadSharedBlob: SharedBlobLoader
): DifferenceState {
  const key = `${before.src}\n${after.src}`;
  const [settled, setSettled] = useState<{ key: string; state: DifferenceState }>();
  const done = settled?.key === key;
  const sources = useRef({ after, before });
  useEffect(() => {
    sources.current = { after, before };
  });

  useEffect(() => {
    if (!enabled || done) return undefined;
    const controller = new AbortController();
    const { signal } = controller;
    const settle = (state: DifferenceState) => {
      if (!signal.aborted) setSettled({ key, state });
    };
    void Promise.all([
      decodedImage(sources.current.before, loadSharedBlob, signal),
      decodedImage(sources.current.after, loadSharedBlob, signal),
    ])
      .then(([beforeImage, afterImage]) => {
        const area =
          Math.max(beforeImage.naturalWidth, afterImage.naturalWidth) *
          Math.max(beforeImage.naturalHeight, afterImage.naturalHeight);
        const reduction = Math.min(1, Math.sqrt(maxComparedPixels / area));
        settle({
          difference: imageDifference(
            pixelsOf(beforeImage, reduction),
            pixelsOf(afterImage, reduction)
          ),
          status: "ready",
        });
      })
      .catch(() => settle({ status: "unavailable" }));
    return () => controller.abort();
  }, [done, enabled, key, loadSharedBlob]);

  return done ? settled.state : differenceLoading;
}

async function decodedImage(
  image: ChatPanelImageCompareImage,
  loadSharedBlob: SharedBlobLoader,
  signal: AbortSignal
) {
  const loader = image.read ?? image.loadFullImage;
  // Its bytes are read through an address of their own, so the canvas the image is drawn on stays readable.
  const address = loader
    ? URL.createObjectURL(await loadSharedBlob(image, loader, signal))
    : undefined;
  try {
    const element = new Image();
    // Without its bytes the image loads again, with leave to read its pixels.
    if (!address) element.crossOrigin = "anonymous";
    element.src = address ?? image.src;
    await element.decode();
    signal.throwIfAborted();
    return element;
  } finally {
    if (address) URL.revokeObjectURL(address);
  }
}

function pixelsOf(image: HTMLImageElement, reduction: number) {
  const canvas = document.createElement("canvas");
  canvas.width = Math.max(1, Math.round(image.naturalWidth * reduction));
  canvas.height = Math.max(1, Math.round(image.naturalHeight * reduction));
  const context = canvas.getContext("2d", { willReadFrequently: true });
  if (!context) throw new Error("Canvas is not available.");
  context.drawImage(image, 0, 0, canvas.width, canvas.height);
  return context.getImageData(0, 0, canvas.width, canvas.height);
}

/** The area that holds both images from their top left corner, or the one whose size is known. */
function unionSize({ after, before }: NaturalSizes): Size | undefined {
  if (!before || !after) return before ?? after;
  return {
    height: Math.max(before.height, after.height),
    width: Math.max(before.width, after.width),
  };
}

/** A part of the compared area as a CSS percentage of the whole. */
const shareOf = (part: number, whole: number) => `${(part / whole) * 100}%`;

/** The compared area's size, for the style sheet to fit a frame to its pane with the pictures' ratio kept. */
const naturalSizeStyle = (natural: Size | undefined) =>
  natural
    ? ({
        "--chat-panel-image-compare-natural-width": natural.width,
        "--chat-panel-image-compare-natural-height": natural.height,
      } as CSSProperties)
    : undefined;

const pixelSize = ({ height, width }: Size) => `${width} × ${height}`;

/** "1280 × 800 · 34KB": what is known of one picture. */
const imageFacts = (size: Size | undefined, fileSize: number | undefined) =>
  [
    ...(size ? [pixelSize(size)] : []),
    ...(fileSize === undefined ? [] : [formatMediaFileSize(fileSize)]),
  ].join(" · ");

/** One fact of the pair: "40KB → 42KB", or the fact once when the change left it as it was. */
const change = (before: string | undefined, after: string | undefined) =>
  before && after && before !== after ? `${before} → ${after}` : (after ?? before);

/** The pair's facts in one line: "800 × 600 → 800 × 640 · 40KB". */
function pairFacts(
  sizes: NaturalSizes,
  beforeFileSize: number | undefined,
  afterFileSize: number | undefined
) {
  const facts = [
    change(
      sizes.before && pixelSize(sizes.before),
      sizes.after && pixelSize(sizes.after)
    ),
    change(
      beforeFileSize === undefined ? undefined : formatMediaFileSize(beforeFileSize),
      afterFileSize === undefined ? undefined : formatMediaFileSize(afterFileSize)
    ),
  ].filter((fact) => fact !== undefined);
  return facts.length > 0 ? facts.join(" · ") : undefined;
}
