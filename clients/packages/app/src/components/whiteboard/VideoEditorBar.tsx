/**
 * The bottom floating Video Editor Bar (`whiteboard-contract.md` v6 §7.5).
 *
 * While open it takes the Canvas Dock's place. Row 1 is a balanced 3-column
 * control header (title, history, split │ transport │ speed, loop, mute, close).
 * Row 2 is an adaptive time ruler over a 44px filmstrip with live trim handles.
 *
 * Scrubbing, trim drags and the playing playhead never re-render React: they
 * write CSS custom properties and transforms on the timeline (no layout reads
 * per move). A trim drag commits once on pointer-up, as one undoable step.
 * The bar owns no animation frame or timer; the canvas renderer drives the
 * playhead through `handleRef.setPlayhead` only while a video plays.
 */

import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import {
  ArrowRedoIcon,
  ArrowsRepeatIcon,
  ArrowUndoIcon,
  PauseIcon,
  PlayIcon,
  ResetIcon,
  VolumeHighIcon,
  VolumeOffIcon,
} from "@comma/ui/components/icons";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuTrigger,
  menuSurfaceClasses,
} from "@comma/ui/components/menu";
import { Tooltip } from "@comma/ui/components/tooltip";
import { cx } from "@comma/ui/components/utils";
import {
  memo,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type PointerEvent as ReactPointerEvent,
  type ReactNode,
  type RefObject,
} from "react";
import {
  MIN_VIDEO_TRIM_MS,
  WHITEBOARD_VIDEO_SPEEDS,
  type WhiteboardVideoPlaybackRate,
} from "./engine/schema";
import {
  clampTimecodePillX,
  computeRulerTicks,
  formatPlayheadTime,
  isUnderTimecodePill,
  resolveTrimDrag,
  rulerMarkSpan,
  type TrimDragPart,
} from "./engine/videoTimeline";
import { whiteboardMediaTitle } from "./mediaTitle";
import {
  whiteboardFloatingSurfaceClasses,
  whiteboardRaisedShadowClasses,
  whiteboardToolbarButtonFocusClasses,
} from "./WhiteboardChrome";

/** Widest the bar gets; it is `min(viewport - 24px, 780px)` wide. */
export const VIDEO_EDITOR_BAR_MAX_W = 780;
/** Thumbnails sampled for the filmstrip. */
export const VIDEO_EDITOR_FILMSTRIP_FRAMES = 12;
/** One frame step for `←` / `→`. */
export const VIDEO_FRAME_STEP_MS = 33;

const TRIM_HANDLE_W = 10;

/** The bar's width for a canvas `viewportW` wide. */
export function videoEditorBarWidth(viewportW: number): number {
  return Math.max(0, Math.min(viewportW - 24, VIDEO_EDITOR_BAR_MAX_W));
}

export interface VideoEditorBarHandle {
  /** Moves the playhead without a React render (playback frames, drags). */
  setPlayhead: (ms: number) => void;
  /** Laid-out height of the bar in CSS pixels (0 before layout). */
  heightPx: () => number;
}

export interface VideoEditorBarProps {
  portalScopeId?: string | undefined;
  handleRef?: RefObject<VideoEditorBarHandle | null> | undefined;
  title: string;
  /** Width the bar lays out for (see `videoEditorBarWidth`). */
  barWidth: number;
  durationMs: number;
  startMs: number;
  endMs: number;
  currentTimeMs: number;
  isPlaying: boolean;
  muted: boolean;
  loop: boolean;
  playbackRate: WhiteboardVideoPlaybackRate;
  canUndo: boolean;
  canRedo: boolean;
  canSplit: boolean;
  /** False for External Guests without server FFmpeg video-export: keeps playback/scrub/mute preview, hides trim/speed/split writes. */
  canEditVideo?: boolean | undefined;
  isTrimmed: boolean;
  isBusy?: boolean | undefined;
  filmstripFrames: readonly string[];
  posterUrl?: string | null | undefined;
  onTogglePlay: () => void;
  /** Live seek during a drag (no React state). */
  onSeek: (ms: number) => void;
  /** Final seek position when a scrub or trim drag ends. */
  onSeekEnd: (ms: number) => void;
  onTrimDragStart: () => void;
  onCommitTrim: (startMs: number, endMs: number) => void;
  onSplit: () => void;
  onResetTrim: () => void;
  onUndo: () => void;
  onRedo: () => void;
  onSetSpeed: (rate: WhiteboardVideoPlaybackRate) => void;
  onToggleLoop: () => void;
  onToggleMute: () => void;
  onClose: () => void;
}

function BarDivider() {
  return (
    <span
      aria-hidden
      className="mx-xxs h-4 w-[length:var(--border-width-0-5)] shrink-0 self-center bg-border-primary"
    />
  );
}

function BarIconButton({
  label,
  icon,
  shortcut,
  active,
  isDisabled = false,
  testId,
  onPress,
}: {
  label: string;
  icon: ReactNode;
  shortcut?: string | readonly string[] | undefined;
  active?: boolean | undefined;
  isDisabled?: boolean | undefined;
  testId: string;
  onPress: () => void;
}) {
  return (
    <Tooltip content={label} placement="top" {...(shortcut ? { shortcut } : {})}>
      <Button
        hierarchy="tertiary-gray"
        size="medium"
        iconOnly
        isDisabled={isDisabled}
        iconLeading={icon}
        aria-label={label}
        {...(active === undefined ? {} : { "aria-pressed": active })}
        data-testid={testId}
        className={cx(
          "shrink-0 rounded-md disabled:opacity-40",
          whiteboardToolbarButtonFocusClasses,
          active ? "bg-quaternary text-primary hover:bg-quaternary" : "text-secondary"
        )}
        onPress={onPress}
      />
    </Tooltip>
  );
}

function VideoSplitIcon() {
  return (
    <svg width="14" height="14" viewBox="0 0 14 14" fill="none" aria-hidden="true">
      <path
        d="M5 3.25H3.25C2.56 3.25 2 3.81 2 4.5V9.5C2 10.19 2.56 10.75 3.25 10.75H5M9 3.25H10.75C11.44 3.25 12 3.81 12 4.5V9.5C12 10.19 11.44 10.75 10.75 10.75H9M7 1.75V12.25"
        stroke="currentColor"
        strokeWidth="1.6"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

export const VideoEditorBar = memo(function VideoEditorBar({
  handleRef,
  title,
  barWidth,
  durationMs,
  startMs,
  endMs,
  currentTimeMs,
  isPlaying,
  muted,
  loop,
  playbackRate,
  canUndo,
  canRedo,
  canSplit,
  canEditVideo = true,
  isTrimmed,
  isBusy = false,
  filmstripFrames,
  posterUrl,
  onTogglePlay,
  onSeek,
  onSeekEnd,
  onTrimDragStart,
  onCommitTrim,
  onSplit,
  onResetTrim,
  onUndo,
  onRedo,
  onSetSpeed,
  onToggleLoop,
  onToggleMute,
  onClose,
  portalScopeId,
}: VideoEditorBarProps) {
  const messages = useCommaMessages();
  const timelineRef = useRef<HTMLDivElement | null>(null);
  const trackRef = useRef<HTMLDivElement | null>(null);
  const pillRef = useRef<HTMLSpanElement | null>(null);
  // Each moving part gets its own transform: no ancestor style write per frame
  const playheadRef = useRef<HTMLDivElement | null>(null);
  const scrimStartRef = useRef<HTMLDivElement | null>(null);
  const scrimEndRef = useRef<HTMLDivElement | null>(null);
  const railRefs = useRef<(HTMLDivElement | null)[]>([]);
  const handleStartRef = useRef<HTMLDivElement | null>(null);
  const handleEndRef = useRef<HTMLDivElement | null>(null);
  const currentLabelRef = useRef<HTMLSpanElement | null>(null);
  const totalLabelRef = useRef<HTMLSpanElement | null>(null);
  const [trackW, setTrackW] = useState(() =>
    Math.max(0, Math.min(barWidth, VIDEO_EDITOR_BAR_MAX_W) - 28)
  );
  const trackWRef = useRef(trackW);
  trackWRef.current = trackW;

  // Latest committed values for the imperative paths
  const live = useRef({ durationMs, startMs, endMs });
  live.current = { durationMs, startMs, endMs };
  const dragRef = useRef<{
    mode: TrimDragPart;
    left: number;
    width: number;
    startMs: number;
    endMs: number;
    ms: number;
  } | null>(null);
  const playheadMsRef = useRef(currentTimeMs);

  // The pill's text is fixed-width tabular digits: measure it once, not per frame
  const pillWRef = useRef(0);
  const pillWidth = () => {
    if (pillWRef.current <= 0) pillWRef.current = pillRef.current?.offsetWidth ?? 0;
    return pillWRef.current || 52;
  };

  // Ruler marks the pill may cover: hidden under it, so no label shows half-cut
  const marksRef = useRef<
    { el: HTMLElement | null; left: number; right: number; hidden: boolean }[]
  >([]);
  const hideMarksUnderPill = (pillLeft: number, pillW: number) => {
    for (const mark of marksRef.current) {
      const hidden = isUnderTimecodePill(mark, pillLeft, pillW);
      if (mark.el && hidden !== mark.hidden) {
        mark.hidden = hidden;
        mark.el.style.opacity = hidden ? "0" : "";
      }
    }
  };

  const applyRange = (s: number, e: number) => {
    const d = Math.max(1, live.current.durationMs);
    const fs = Math.max(0, Math.min(1, s / d));
    const fe = Math.max(fs, Math.min(1, e / d));
    // Percent translations are of each part's own width, which is the track's
    if (scrimStartRef.current) scrimStartRef.current.style.transform = `scaleX(${fs})`;
    if (scrimEndRef.current) scrimEndRef.current.style.transform = `scaleX(${1 - fe})`;
    for (const rail of railRefs.current) {
      if (rail)
        rail.style.transform = `translate3d(${fs * 100}%, 0, 0) scaleX(${fe - fs})`;
    }
    if (handleStartRef.current) {
      handleStartRef.current.style.transform = `translate3d(${fs * 100}%, 0, 0)`;
    }
    if (handleEndRef.current) {
      handleEndRef.current.style.transform = `translate3d(${(fe - 1) * 100}%, 0, 0)`;
    }
    const tot = totalLabelRef.current;
    if (tot) {
      const text = formatPlayheadTime(Math.max(0, e - s));
      if (tot.textContent !== text) tot.textContent = text;
    }
  };

  const applyPlayhead = (ms: number) => {
    playheadMsRef.current = ms;
    const { durationMs: d, startMs: s } = live.current;
    const line = playheadRef.current;
    if (line) {
      const f = Math.max(0, Math.min(1, ms / Math.max(1, d)));
      line.style.transform = `translate3d(${f * 100}%, 0, 0)`;
    }
    const pill = pillRef.current;
    if (pill) {
      const text = formatPlayheadTime(ms);
      if (pill.textContent !== text) pill.textContent = text;
      const pillW = pillWidth();
      const left = clampTimecodePillX(d > 0 ? ms / d : 0, trackWRef.current, pillW);
      pill.style.transform = `translate3d(${left}px, 0, 0)`;
      hideMarksUnderPill(left, pillW);
    }
    const cur = currentLabelRef.current;
    if (cur) {
      const activeStart = dragRef.current ? dragRef.current.startMs : s;
      const text = formatPlayheadTime(Math.max(0, ms - activeStart));
      if (cur.textContent !== text) cur.textContent = text;
    }
  };

  const rootRef = useRef<HTMLElement | null>(null);
  const applyPlayheadRef = useRef(applyPlayhead);
  applyPlayheadRef.current = applyPlayhead;
  useLayoutEffect(() => {
    if (!handleRef) return undefined;
    handleRef.current = {
      setPlayhead: (ms) => {
        if (dragRef.current) return;
        applyPlayheadRef.current(ms);
      },
      heightPx: () => rootRef.current?.getBoundingClientRect().height ?? 0,
    };
    return () => {
      handleRef.current = null;
    };
  }, [handleRef]);

  // Committed trim and settled time from props (skipped while a drag owns them)
  useLayoutEffect(() => {
    if (!dragRef.current) applyRange(startMs, endMs);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [startMs, endMs, durationMs]);
  useLayoutEffect(() => {
    if (!dragRef.current) applyPlayhead(currentTimeMs);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [currentTimeMs, startMs, durationMs, trackW]);

  useEffect(() => {
    const el = trackRef.current;
    if (!el || typeof ResizeObserver === "undefined") return undefined;
    const ro = new ResizeObserver((entries) => {
      const entry = entries[0];
      if (!entry) return;
      const w = Math.round(entry.contentRect.width);
      if (w > 0) setTrackW(w);
    });
    ro.observe(el);
    return () => ro.disconnect();
  }, []);

  // Clips shorter than one minimum trim span cannot be trimmed, split or scrubbed
  const interactive = durationMs >= MIN_VIDEO_TRIM_MS;

  const moveDrag = (clientX: number) => {
    const drag = dragRef.current;
    if (!drag) return;
    const frac = drag.width > 0 ? (clientX - drag.left) / drag.width : 0;
    const next = resolveTrimDrag(
      drag.mode,
      frac,
      drag.startMs,
      drag.endMs,
      live.current.durationMs,
      MIN_VIDEO_TRIM_MS
    );
    drag.startMs = next.startMs;
    drag.endMs = next.endMs;
    drag.ms = next.playheadMs;
    if (drag.mode !== "scrub") applyRange(drag.startMs, drag.endMs);
    applyPlayhead(drag.ms);
    onSeek(drag.ms);
  };

  const beginDrag = (mode: TrimDragPart) => (e: ReactPointerEvent<HTMLElement>) => {
    if (e.button !== 0 || isBusy || !interactive) return;
    e.stopPropagation();
    e.preventDefault();
    const rect = trackRef.current?.getBoundingClientRect();
    if (!rect) return;
    try {
      e.currentTarget.setPointerCapture(e.pointerId);
    } catch {
      /* Synthetic pointer events may omit capture. */
    }
    dragRef.current = {
      mode,
      left: rect.left,
      width: rect.width,
      startMs: live.current.startMs,
      endMs: live.current.endMs,
      ms: playheadMsRef.current,
    };
    if (mode !== "scrub") {
      timelineRef.current?.setAttribute("data-dragging", "true");
      onTrimDragStart();
    }
    moveDrag(e.clientX);
  };

  const onDragMove = (e: ReactPointerEvent<HTMLElement>) => {
    if (!dragRef.current) return;
    e.stopPropagation();
    moveDrag(e.clientX);
  };

  const endDrag = (e: ReactPointerEvent<HTMLElement>) => {
    const drag = dragRef.current;
    if (!drag) return;
    e.stopPropagation();
    dragRef.current = null;
    timelineRef.current?.removeAttribute("data-dragging");
    try {
      if (e.currentTarget.hasPointerCapture(e.pointerId)) {
        e.currentTarget.releasePointerCapture(e.pointerId);
      }
    } catch {
      /* Ignore release errors. */
    }
    if (
      drag.mode !== "scrub" &&
      (drag.startMs !== live.current.startMs || drag.endMs !== live.current.endMs)
    ) {
      onCommitTrim(drag.startMs, drag.endMs);
    }
    onSeekEnd(drag.ms);
  };

  // A cancelled drag (pointercancel, lost capture) commits nothing: the committed
  // range comes back and the playhead settles inside it
  const cancelDrag = (e: ReactPointerEvent<HTMLElement>) => {
    const drag = dragRef.current;
    if (!drag) return;
    e.stopPropagation();
    dragRef.current = null;
    timelineRef.current?.removeAttribute("data-dragging");
    const { startMs: s, endMs: en } = live.current;
    applyRange(s, en);
    const settled = Math.max(s, Math.min(en, drag.ms));
    applyPlayhead(settled);
    onSeekEnd(settled);
  };

  const dragHandlers = (mode: TrimDragPart) => ({
    onPointerDown: beginDrag(mode),
    onPointerMove: onDragMove,
    onPointerUp: endDrag,
    onPointerCancel: cancelDrag,
    onLostPointerCapture: cancelDrag,
  });

  // Layout tiers by bar width: never wrap, never overlap
  const showTitle = barWidth >= (isTrimmed ? 680 : 580);
  const splitLabel = barWidth >= (isTrimmed ? 520 : 480);
  const resetLabel = barWidth >= 520;
  // Below 460px keep elapsed time only so narrow bars never crowd
  const showTotal = barWidth >= 460;
  const showDividers = barWidth >= 440;
  const symmetric = barWidth >= 360;

  const ticks = computeRulerTicks(durationMs, trackW);
  // Marks in render order (majors, then minors); each element registers itself below
  marksRef.current = [
    ...ticks.majors.map((t) => ({
      ...rulerMarkSpan(t.x, t.align),
      el: null,
      hidden: false,
    })),
    ...ticks.minors.map((x) => ({
      ...rulerMarkSpan(x, "dot"),
      el: null,
      hidden: false,
    })),
  ];
  const markRef = (i: number) => (el: HTMLElement | null) => {
    const mark = marksRef.current[i];
    if (!mark) return;
    mark.el = el;
    // The element may be kept across renders with the opacity last set on it
    if (el) mark.hidden = el.style.opacity === "0";
  };
  const slots =
    filmstripFrames.length > 0
      ? filmstripFrames
      : posterUrl
        ? Array.from({ length: VIDEO_EDITOR_FILMSTRIP_FRAMES }, () => posterUrl)
        : [];
  const effectiveDuration = Math.max(0, endMs - startMs);
  const playLabel = isPlaying
    ? messages.whiteboard_video_pause()
    : messages.whiteboard_video_play();
  const muteLabel = muted
    ? messages.whiteboard_video_unmute()
    : messages.whiteboard_video_mute();

  const left = (
    <div className="flex min-w-0 items-center justify-self-start gap-xs">
      {showTitle ? (
        <>
          <span
            className="max-w-[108px] min-w-0 truncate text-sm font-medium text-primary"
            data-testid="whiteboard-video-editor-title"
          >
            {whiteboardMediaTitle(title, "video")}
          </span>
          <BarDivider />
        </>
      ) : null}
      <BarIconButton
        label={messages.whiteboard_undo()}
        icon={<ArrowUndoIcon />}
        shortcut={["⌘", "Z"]}
        isDisabled={!canUndo}
        testId="whiteboard-video-editor-undo"
        onPress={onUndo}
      />
      <BarIconButton
        label={messages.whiteboard_redo()}
        icon={<ArrowRedoIcon />}
        shortcut={["⇧", "⌘", "Z"]}
        isDisabled={!canRedo}
        testId="whiteboard-video-editor-redo"
        onPress={onRedo}
      />
      {canEditVideo ? (
        <>
          {showDividers ? <BarDivider /> : null}
          {splitLabel ? (
            <Tooltip
              content={
                canSplit
                  ? messages.whiteboard_video_split()
                  : messages.whiteboard_video_split_hint()
              }
              placement="top"
              shortcut="S"
            >
              <Button
                hierarchy="tertiary-gray"
                size="medium"
                isDisabled={isBusy || !canSplit}
                iconLeading={<VideoSplitIcon />}
                className={cx(
                  "shrink-0 rounded-md text-primary disabled:opacity-40",
                  whiteboardToolbarButtonFocusClasses
                )}
                data-testid="whiteboard-video-split"
                onPress={onSplit}
              >
                {messages.whiteboard_video_split()}
              </Button>
            </Tooltip>
          ) : (
            <BarIconButton
              label={
                canSplit
                  ? messages.whiteboard_video_split()
                  : messages.whiteboard_video_split_hint()
              }
              icon={<VideoSplitIcon />}
              shortcut="S"
              isDisabled={isBusy || !canSplit}
              testId="whiteboard-video-split"
              onPress={onSplit}
            />
          )}
          {isTrimmed ? (
            resetLabel ? (
              <Tooltip content={messages.whiteboard_video_reset_trim()} placement="top">
                <Button
                  hierarchy="tertiary-gray"
                  size="medium"
                  isDisabled={isBusy}
                  aria-label={messages.whiteboard_video_reset_trim()}
                  className={cx(
                    "shrink-0 rounded-md px-sm text-secondary hover:text-primary",
                    whiteboardToolbarButtonFocusClasses
                  )}
                  data-testid="whiteboard-video-reset-trim"
                  onPress={onResetTrim}
                >
                  {messages.whiteboard_video_reset()}
                </Button>
              </Tooltip>
            ) : (
              <BarIconButton
                label={messages.whiteboard_video_reset_trim()}
                icon={<ResetIcon />}
                isDisabled={isBusy}
                testId="whiteboard-video-reset-trim"
                onPress={onResetTrim}
              />
            )
          ) : null}
        </>
      ) : null}
    </div>
  );

  const center = (
    <div className="flex items-center justify-self-center gap-sm">
      <Tooltip content={playLabel} placement="top" shortcut="Space">
        <Button
          hierarchy="tertiary-gray"
          size="medium"
          iconOnly
          isDisabled={isBusy}
          iconLeading={isPlaying ? <PauseIcon /> : <PlayIcon />}
          aria-label={playLabel}
          data-testid="whiteboard-video-play-toggle"
          className={cx(
            "shrink-0 rounded-md bg-secondary text-primary hover:bg-quaternary",
            whiteboardToolbarButtonFocusClasses,
            !isPlaying && "[&_svg]:translate-x-[0.5px]"
          )}
          onPress={onTogglePlay}
        />
      </Tooltip>
      <div className="flex items-center gap-xs">
        <span
          ref={currentLabelRef}
          className="text-xs font-medium text-primary tabular-nums"
          data-testid="whiteboard-video-time-current"
        >
          {formatPlayheadTime(Math.max(0, currentTimeMs - startMs))}
        </span>
        {showTotal ? (
          <>
            <span aria-hidden className="text-xs text-quaternary">
              /
            </span>
            <span
              ref={totalLabelRef}
              className="text-xs font-medium text-tertiary tabular-nums"
              data-testid="whiteboard-video-time-total"
            >
              {formatPlayheadTime(effectiveDuration)}
            </span>
          </>
        ) : null}
      </div>
    </div>
  );

  const right = (
    <div className="flex min-w-0 items-center justify-self-end gap-xs">
      {canEditVideo ? (
        <MenuTrigger>
          <Tooltip content={messages.whiteboard_video_speed()} placement="top">
            <Button
              hierarchy="tertiary-gray"
              size="medium"
              isDisabled={isBusy}
              aria-label={`${messages.whiteboard_video_speed()} ${playbackRate}×`}
              data-testid="whiteboard-video-speed"
              className={cx(
                "min-w-9 shrink-0 rounded-md px-xs text-xs tabular-nums",
                whiteboardToolbarButtonFocusClasses,
                playbackRate !== 1
                  ? "bg-quaternary text-primary hover:bg-quaternary"
                  : "text-secondary"
              )}
            >
              {`${playbackRate}×`}
            </Button>
          </Tooltip>
          <MenuPopover
            placement="top end"
            offset={8}
            data-whiteboard-portal={portalScopeId}
          >
            <Menu
              aria-label={messages.whiteboard_video_speed()}
              className={cx(menuSurfaceClasses, "w-28 py-sm")}
              selectionMode="single"
              disallowEmptySelection
              selectedKeys={[`speed:${playbackRate}`]}
              onAction={(key) => {
                const rate = Number(
                  String(key).slice(6)
                ) as WhiteboardVideoPlaybackRate;
                onSetSpeed(rate);
              }}
            >
              {WHITEBOARD_VIDEO_SPEEDS.map((speed) => (
                <MenuItem
                  key={speed}
                  id={`speed:${speed}`}
                  selectionIndicator="check"
                  textValue={`${speed}×`}
                >
                  <span className="tabular-nums">{`${speed}×`}</span>
                </MenuItem>
              ))}
            </Menu>
          </MenuPopover>
        </MenuTrigger>
      ) : null}
      <BarIconButton
        label={messages.whiteboard_video_loop()}
        icon={<ArrowsRepeatIcon />}
        shortcut="L"
        active={loop}
        isDisabled={isBusy}
        testId="whiteboard-video-loop-toggle"
        onPress={onToggleLoop}
      />
      <BarIconButton
        label={muteLabel}
        icon={muted ? <VolumeOffIcon /> : <VolumeHighIcon />}
        shortcut="M"
        active={muted}
        isDisabled={isBusy}
        testId="whiteboard-video-mute-toggle"
        onPress={onToggleMute}
      />
      {showDividers ? <BarDivider /> : null}
      <Tooltip
        content={messages.whiteboard_video_editor_close()}
        placement="top"
        shortcut="Esc"
      >
        <Button
          hierarchy="primary"
          size="medium"
          aria-label={messages.whiteboard_video_done()}
          data-testid="whiteboard-video-editor-close"
          className={cx(
            "shrink-0 rounded-md bg-fg-primary px-md text-xs font-medium text-[color:var(--color-bg-primary)] hover:opacity-90",
            whiteboardToolbarButtonFocusClasses
          )}
          onPress={onClose}
        >
          {messages.whiteboard_video_done()}
        </Button>
      </Tooltip>
    </div>
  );

  return (
    <section
      ref={rootRef}
      className={cx(
        // Own compositor layer: per-frame overlay moves on the canvas never repaint the bar
        "pointer-events-auto absolute bottom-3 left-1/2 z-30 flex -translate-x-1/2 flex-col rounded-2xl will-change-transform [contain:layout_style]",
        whiteboardFloatingSurfaceClasses,
        whiteboardRaisedShadowClasses
      )}
      style={{ width: `min(calc(100% - 24px), ${VIDEO_EDITOR_BAR_MAX_W}px)` }}
      aria-label={messages.whiteboard_video_editor()}
      data-testid="whiteboard-video-editor"
      onPointerDown={(e) => e.stopPropagation()}
    >
      {/* Row 1: control header */}
      <div
        className={cx(
          "h-[42px] items-center gap-xs border-b-[length:var(--border-width-0-5)] border-secondary px-md",
          symmetric ? "grid grid-cols-[1fr_auto_1fr]" : "flex justify-between"
        )}
      >
        {left}
        {center}
        {right}
      </div>

      {/* Row 2: time ruler + filmstrip */}
      <div className="px-[14px] pt-md pb-[12px] [contain:layout_paint]">
        <div
          ref={timelineRef}
          className="group/track relative"
          data-trimmed={isTrimmed ? "true" : undefined}
          data-testid="whiteboard-video-timeline"
        >
          {/* Ruler (22px): adaptive majors + minor dots; scrubs on press */}
          <div
            className={cx(
              "relative h-[22px] touch-none",
              interactive && "cursor-pointer"
            )}
            data-testid="whiteboard-video-ruler"
            {...dragHandlers("scrub")}
          >
            {ticks.majors.map((t, i) => (
              <span
                key={`m${t.ms}`}
                ref={markRef(i)}
                data-testid="whiteboard-video-ruler-label"
                className={cx(
                  "pointer-events-none absolute top-[5px] text-[11px] leading-3 text-tertiary tabular-nums",
                  t.align === "center" && "-translate-x-1/2"
                )}
                style={{ left: `${t.x}px` }}
              >
                {t.label}
              </span>
            ))}
            {ticks.minors.map((x, i) => (
              <span
                key={`d${x}`}
                ref={markRef(ticks.majors.length + i)}
                aria-hidden
                className="pointer-events-none absolute top-[10px] size-0.5 -translate-x-1/2 rounded-full bg-fg-quaternary"
                style={{ left: `${x}px` }}
              />
            ))}
          </div>

          {/* Filmstrip + trim track (44px) */}
          <div
            ref={trackRef}
            className={cx(
              "relative mt-xxs h-11 touch-none overflow-hidden rounded-lg bg-secondary",
              interactive && "cursor-pointer"
            )}
            data-testid="whiteboard-trim-track"
            {...dragHandlers("scrub")}
          >
            {slots.length > 0 ? (
              <div
                className="pointer-events-none absolute inset-0 grid [contain:strict]"
                style={{
                  gridTemplateColumns: `repeat(${VIDEO_EDITOR_FILMSTRIP_FRAMES}, minmax(0, 1fr))`,
                }}
                data-testid="whiteboard-trim-filmstrip"
              >
                {slots.slice(0, VIDEO_EDITOR_FILMSTRIP_FRAMES).map((src, idx) => (
                  <img
                    key={idx}
                    src={src}
                    alt=""
                    draggable={false}
                    className="size-full object-cover"
                  />
                ))}
              </div>
            ) : null}

            {/* Trimmed-out scrims */}
            <div
              ref={scrimStartRef}
              className="pointer-events-none absolute inset-0 origin-left bg-black/[0.48] will-change-transform"
              style={{ transform: "scaleX(0)" }}
            />
            <div
              ref={scrimEndRef}
              className="pointer-events-none absolute inset-0 origin-right bg-black/[0.48] will-change-transform"
              style={{ transform: "scaleX(0)" }}
            />

            {/* Rails: 1px hairline at full range; 2px accent when trimmed, hovered or dragged */}
            {(["top-0", "bottom-0"] as const).map((edge, i) => (
              <div
                key={edge}
                ref={(el) => {
                  railRefs.current[i] = el;
                }}
                aria-hidden
                className={cx(
                  "pointer-events-none absolute inset-x-0 h-px origin-left bg-border-primary will-change-transform",
                  "group-hover/track:h-0.5 group-hover/track:bg-[#0D99FF]",
                  "group-data-[trimmed=true]/track:h-0.5 group-data-[trimmed=true]/track:bg-[#0D99FF]",
                  "group-data-[dragging=true]/track:h-0.5 group-data-[dragging=true]/track:bg-[#0D99FF]",
                  edge
                )}
              />
            ))}

            {/* Trim handles: 10px wide inside the range, 16px hit slop */}
            {interactive && canEditVideo ? (
              <>
                <div
                  ref={handleStartRef}
                  className="pointer-events-none absolute inset-0 will-change-transform"
                >
                  <button
                    type="button"
                    aria-label={messages.video_trim_start()}
                    data-testid="whiteboard-trim-handle-start"
                    className={cx(
                      "pointer-events-auto absolute inset-y-0 left-0 flex cursor-ew-resize touch-none items-center justify-center rounded-s-lg outline-none",
                      "bg-white/90 group-hover/track:bg-[#0D99FF] group-data-[dragging=true]/track:bg-[#0D99FF] group-data-[trimmed=true]/track:bg-[#0D99FF]",
                      "before:absolute before:inset-y-0 before:-inset-x-[3px] before:content-['']"
                    )}
                    style={{ width: `${TRIM_HANDLE_W}px` }}
                    {...dragHandlers("start")}
                  >
                    <span className="h-3.5 w-0.5 rounded-full bg-black/45 group-hover/track:bg-white group-data-[dragging=true]/track:bg-white group-data-[trimmed=true]/track:bg-white" />
                  </button>
                </div>
                <div
                  ref={handleEndRef}
                  className="pointer-events-none absolute inset-0 will-change-transform"
                >
                  <button
                    type="button"
                    aria-label={messages.video_trim_end()}
                    data-testid="whiteboard-trim-handle-end"
                    className={cx(
                      "pointer-events-auto absolute inset-y-0 right-0 flex cursor-ew-resize touch-none items-center justify-center rounded-e-lg outline-none",
                      "bg-white/90 group-hover/track:bg-[#0D99FF] group-data-[dragging=true]/track:bg-[#0D99FF] group-data-[trimmed=true]/track:bg-[#0D99FF]",
                      "before:absolute before:inset-y-0 before:-inset-x-[3px] before:content-['']"
                    )}
                    style={{ width: `${TRIM_HANDLE_W}px` }}
                    {...dragHandlers("end")}
                  >
                    <span className="h-3.5 w-0.5 rounded-full bg-black/45 group-hover/track:bg-white group-data-[dragging=true]/track:bg-white group-data-[trimmed=true]/track:bg-white" />
                  </button>
                </div>
              </>
            ) : null}
          </div>

          {/* Playhead: 1.5px line from the pill down through the filmstrip */}
          <div
            ref={playheadRef}
            aria-hidden
            className="pointer-events-none absolute inset-x-0 top-[20px] bottom-0 z-10 will-change-transform"
          >
            <span className="absolute inset-y-0 left-0 w-[1.5px] -translate-x-1/2 rounded-full bg-fg-primary shadow-[0_0_0_0.5px_var(--color-bg-primary)]" />
          </div>
          <span
            ref={pillRef}
            className="pointer-events-none absolute top-0 left-0 z-20 flex h-5 items-center rounded-md bg-fg-primary px-xs text-[11px] font-medium text-[color:var(--color-bg-primary)] tabular-nums will-change-transform [contain:layout_paint]"
            data-testid="whiteboard-video-playhead-time"
          >
            {formatPlayheadTime(currentTimeMs)}
          </span>
        </div>
      </div>
    </section>
  );
});
