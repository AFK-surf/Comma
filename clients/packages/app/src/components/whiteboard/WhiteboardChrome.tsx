/**
 * Floating chrome of the whiteboard canvas: the shared surface classes, the
 * top-center connection status banner (shown only on reconnecting / read-only),
 * the bottom-center canvas dock (item scrubber, fit, history, grid, background,
 * zoom) and the canvas background picker. The canvas stays full-bleed under all
 * of it. Navigation chrome is always the dark surface (`NAV_THEME`), like a
 * tooltip; the selection toolbar follows the app theme.
 */

import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import {
  ArrowsRepeatIcon,
  ChevronLeftSmallIcon,
  ChevronRightSmallIcon,
  ChevronTopSmallIcon,
  CircleXFilledIcon,
  FullScreenIcon,
  MinusSmallIcon,
  PlusSmallIcon,
  XIcon,
} from "@comma/ui/components/icons";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
  menuSurfaceClasses,
} from "@comma/ui/components/menu";
import { Tooltip } from "@comma/ui/components/tooltip";
import { cx } from "@comma/ui/components/utils";
import {
  useEffect,
  useRef,
  useState,
  type CSSProperties,
  type PointerEvent as ReactPointerEvent,
  type ReactNode,
} from "react";
import {
  Dialog as AriaDialog,
  DialogTrigger,
  Input,
  Radio,
  RadioGroup,
} from "react-aria-components";
import type { CollabConnectionState } from "./engine/collab";
import {
  hexToHsv,
  hsvToHex,
  isDarkCanvasBackground,
  isWhiteboardBackgroundPreset,
  type HsvColor,
  resolveCanvasBackground,
  WHITEBOARD_BG_PRESETS,
  type WhiteboardBackground,
  type WhiteboardBackgroundPreset,
} from "./engine/schema";

/** The theme scope of the navigation chrome and its popovers. */
export const NAV_THEME = "Dark mode";

/** Fill and hairline of every floating surface over the canvas. */
export const whiteboardFloatingSurfaceClasses =
  "border-[length:var(--border-width-0-5)] border-primary bg-popup-primary dark:bg-popup-secondary";

/**
 * Focus ring of buttons inside a floating toolbar: an inset hairline, so it
 * never spreads over the 4px gap to the toolbar's edge.
 */
export const whiteboardToolbarButtonFocusClasses =
  "focus-visible:shadow-[inset_0_0_0_1.5px_var(--color-border-primary)]!";

/** Corner HUD elevation; in dark mode a 0.5px top highlight lifts the surface. */
export const whiteboardHudShadowClasses =
  "shadow-sm dark:shadow-[inset_0_0.5px_0_0_var(--color-alpha-white-10),var(--shadow-sm)]";

/** Selection toolbar elevation, one step above the HUD. */
export const whiteboardRaisedShadowClasses =
  "shadow-md dark:shadow-[inset_0_0.5px_0_0_var(--color-alpha-white-10),var(--shadow-md)]";

/** The dock and status pill: dark surface, top highlight, a soft lift off the canvas. */
const navSurfaceClasses = cx(
  whiteboardFloatingSurfaceClasses,
  "shadow-[inset_0_0.5px_0_0_var(--color-alpha-white-10),var(--shadow-lg)]"
);

const stopCanvasPointer = (e: { stopPropagation: () => void }) => e.stopPropagation();

export function HudDivider() {
  return (
    <span
      aria-hidden
      className="mx-xs h-4 w-[length:var(--border-width-0-5)] shrink-0 bg-border-primary"
    />
  );
}

/**
 * A 32px icon button of the dock. `active` shows a toggle's state: on is
 * a soft neutral fill with primary ink, off is tertiary ink.
 */
export function HudIconButton({
  label,
  icon,
  onPress,
  isDisabled = false,
  active,
  shortcut,
  testId,
}: {
  label: string;
  icon: ReactNode;
  onPress: () => void;
  isDisabled?: boolean;
  active?: boolean;
  shortcut?: string | readonly string[];
  testId?: string;
}) {
  return (
    <Tooltip content={label} placement="top" {...(shortcut ? { shortcut } : {})}>
      <Button
        hierarchy="tertiary-gray"
        size="normal"
        iconOnly
        isDisabled={isDisabled}
        iconLeading={icon}
        aria-label={label}
        {...(active === undefined ? {} : { "aria-pressed": active })}
        data-testid={testId}
        className={cx(
          "rounded-lg text-secondary disabled:text-secondary disabled:opacity-40",
          active === true && "bg-quaternary text-primary hover:bg-quaternary",
          active === false && "text-tertiary"
        )}
        onPress={onPress}
      />
    </Tooltip>
  );
}

// ---------------------------------------------------------------------------
// Connection status banner (top center, abnormal states only)
// ---------------------------------------------------------------------------

/**
 * Compact top-center status pill shown only during abnormal collaboration states
 * (`reconnecting` or `readonly_ended`). Returns `null` in normal states so the
 * top of the canvas stays completely clean.
 */
export function BoardBreadcrumb({
  connectionState,
}: {
  connectionState?: CollabConnectionState | undefined;
}) {
  const messages = useCommaMessages();

  const statusBadge =
    connectionState === "reconnecting"
      ? {
          kind: "reconnecting" as const,
          label: messages.whiteboard_collab_reconnecting(),
        }
      : connectionState === "readonly_ended"
        ? {
            kind: "readonly" as const,
            label: messages.whiteboard_collab_task_ended_readonly(),
          }
        : null;

  if (!statusBadge) return null;

  return (
    <div
      className="pointer-events-none absolute inset-x-0 top-3 z-30 flex justify-center px-3"
      data-theme={NAV_THEME}
    >
      <div
        className={cx(
          "pointer-events-auto inline-flex h-7 max-w-full items-center gap-1.5 rounded-full px-md text-xs font-medium",
          navSurfaceClasses,
          statusBadge.kind === "reconnecting"
            ? "text-warning-primary"
            : "text-secondary"
        )}
        data-testid={`whiteboard-collab-status-${statusBadge.kind}`}
        onPointerDown={stopCanvasPointer}
      >
        <span
          aria-hidden
          className={cx(
            "size-1.5 shrink-0 rounded-full",
            statusBadge.kind === "reconnecting"
              ? "bg-warning-solid"
              : "bg-fg-quaternary"
          )}
        />
        <span className="truncate">{statusBadge.label}</span>
      </div>
    </div>
  );
}

/**
 * Whiteboard-specific failed generation toast, centered directly above the
 * bottom floating chrome (`CanvasDock` or `VideoEditorBar`) with an explicit
 * labeled Retry button and dismiss action.
 */
export function WhiteboardFailedToast({
  label,
  canRetry,
  bottomPx = 66,
  onRetry,
  onDismiss,
}: {
  label: string;
  canRetry: boolean;
  bottomPx?: number | undefined;
  onRetry: () => void;
  onDismiss: () => void;
}) {
  const messages = useCommaMessages();

  return (
    <output
      aria-live="polite"
      data-testid="whiteboard-failed-toast"
      className={cx(
        "pointer-events-auto absolute left-1/2 z-30 flex h-10 max-w-[calc(100%-24px)] -translate-x-1/2 items-center gap-2 rounded-xl ps-3 pe-1.5",
        whiteboardFloatingSurfaceClasses,
        whiteboardRaisedShadowClasses
      )}
      style={{ bottom: `${bottomPx}px` }}
      onPointerDown={stopCanvasPointer}
    >
      <div className="flex min-w-0 items-center gap-2">
        <CircleXFilledIcon
          className="size-4 shrink-0 text-fg-error-primary"
          aria-hidden
        />
        <span
          className="truncate text-sm font-medium text-primary"
          data-testid="whiteboard-failed-toast-label"
        >
          {label}
        </span>
      </div>
      <div className="flex shrink-0 items-center gap-1.5">
        {canRetry ? (
          <Button
            hierarchy="secondary-gray"
            size="medium"
            className="rounded-lg"
            iconLeading={<ArrowsRepeatIcon />}
            data-testid="whiteboard-failed-toast-retry"
            onPress={onRetry}
          >
            {messages.whiteboard_retry()}
          </Button>
        ) : null}
        <Button
          hierarchy="tertiary-gray"
          size="medium"
          iconOnly
          className="rounded-lg text-tertiary hover:text-primary"
          iconLeading={<XIcon />}
          aria-label={messages.whiteboard_dismiss()}
          data-testid="whiteboard-failed-toast-dismiss"
          onPress={onDismiss}
        />
      </div>
    </output>
  );
}

// ---------------------------------------------------------------------------
// Canvas dock (bottom center)
// ---------------------------------------------------------------------------

/** Ticks the scrubber draws at most; longer boards are sampled evenly. */
export const SCRUBBER_MAX_TICKS = 24;
const TICK_SLOT = 10;

/** The item index each tick stands for. */
export function scrubberTickIndices(count: number): number[] {
  if (count <= SCRUBBER_MAX_TICKS) return Array.from({ length: count }, (_, i) => i);
  return Array.from({ length: SCRUBBER_MAX_TICKS }, (_, t) =>
    Math.round((t * (count - 1)) / (SCRUBBER_MAX_TICKS - 1))
  );
}

export interface ScrubberItem {
  id: string;
  title: string;
  /** Object URL of the item's image once it is loaded (read when its card shows). */
  thumb: () => string | null;
}

/**
 * One tick per item. Hovering a tick shows the item's preview card above it;
 * pressing or dragging across the ticks flies the camera to that item.
 */
function ItemScrubber({
  items,
  focusedIndex,
  label,
  onFocusIndex,
}: {
  items: readonly ScrubberItem[];
  focusedIndex: number;
  label: string;
  onFocusIndex: (index: number) => void;
}) {
  const ticks = scrubberTickIndices(items.length);
  const [hoverTick, setHoverTick] = useState<number | null>(null);
  const scrubbingRef = useRef(false);
  const lastIndexRef = useRef(-1);

  const stripRef = useRef<HTMLSpanElement>(null);
  const tickAt = (e: ReactPointerEvent<HTMLDivElement>): number => {
    // Measured on the tick strip, inside the scrubber's padding.
    const rect = (stripRef.current ?? e.currentTarget).getBoundingClientRect();
    const t = Math.floor((e.clientX - rect.left) / TICK_SLOT);
    return Math.max(0, Math.min(ticks.length - 1, t));
  };
  const focusTick = (t: number) => {
    const index = ticks[t]!;
    if (index === lastIndexRef.current) return;
    lastIndexRef.current = index;
    onFocusIndex(index);
  };

  // The tick nearest the focused item stands for it.
  let focusedTick = -1;
  if (focusedIndex >= 0) {
    let best = Infinity;
    ticks.forEach((index, t) => {
      const d = Math.abs(index - focusedIndex);
      if (d < best) {
        best = d;
        focusedTick = t;
      }
    });
  }
  const previewTick = hoverTick;
  const preview = previewTick === null ? null : items[ticks[previewTick]!];
  const previewThumb = preview ? preview.thumb() : null;

  return (
    <div
      data-testid="whiteboard-scrubber"
      className="relative flex h-8 cursor-pointer touch-none items-center rounded-full px-xs has-[:focus-visible]:shadow-focus-gray"
      onPointerDown={(e) => {
        e.stopPropagation();
        try {
          e.currentTarget.setPointerCapture(e.pointerId);
        } catch {
          // Synthetic pointers may not support capture
        }
        scrubbingRef.current = true;
        lastIndexRef.current = -1;
        const t = tickAt(e);
        setHoverTick(t);
        focusTick(t);
      }}
      onPointerMove={(e) => {
        const t = tickAt(e);
        setHoverTick((prev) => (prev === t ? prev : t));
        if (scrubbingRef.current) focusTick(t);
      }}
      onPointerUp={(e) => {
        scrubbingRef.current = false;
        try {
          if (e.currentTarget.hasPointerCapture(e.pointerId)) {
            e.currentTarget.releasePointerCapture(e.pointerId);
          }
        } catch {
          // Ignore release errors on synthetic pointers
        }
      }}
      onPointerLeave={() => {
        if (!scrubbingRef.current) setHoverTick(null);
      }}
    >
      {/* Keyboard and assistive tech walk the items with a native range input. */}
      <input
        type="range"
        className="sr-only"
        min={1}
        max={items.length}
        step={1}
        value={focusedIndex >= 0 ? focusedIndex + 1 : 1}
        aria-label={label}
        aria-valuetext={focusedIndex >= 0 ? items[focusedIndex]?.title : label}
        onChange={(e) => onFocusIndex(Number(e.target.value) - 1)}
      />
      <span
        ref={stripRef}
        className="flex h-full items-center"
        style={{ width: ticks.length * TICK_SLOT }}
      >
        {ticks.map((index, t) => {
          const isFocused = t === focusedTick;
          const isHovered = t === hoverTick;
          return (
            <span
              key={`${t}-${index}`}
              aria-hidden
              className="flex h-full items-center justify-center"
              style={{ width: TICK_SLOT }}
            >
              <span
                className={cx(
                  "block w-[1.5px] rounded-full transition-[height,background-color] duration-[var(--motion-duration-feedback-out)]",
                  isFocused
                    ? "h-4 bg-[var(--color-text-primary)]"
                    : isHovered
                      ? "h-3.5 bg-[var(--color-text-secondary)]"
                      : "h-3 bg-[var(--color-text-quaternary)]"
                )}
              />
            </span>
          );
        })}
      </span>
      {preview && previewTick !== null ? (
        <span
          aria-hidden
          className={cx(
            "pointer-events-none absolute bottom-[calc(100%+14px)] flex w-44 -translate-x-1/2 flex-col overflow-hidden rounded-xl",
            navSurfaceClasses
          )}
          style={{ left: 4 + previewTick * TICK_SLOT + TICK_SLOT / 2 }}
          data-testid="whiteboard-scrubber-preview"
        >
          <span className="m-xs flex h-24 items-center justify-center overflow-hidden rounded-lg bg-tertiary">
            {previewThumb ? (
              <img
                alt=""
                src={previewThumb}
                className="max-h-full max-w-full object-contain"
                draggable={false}
              />
            ) : null}
          </span>
          <span className="truncate px-md pt-xxs pb-sm text-xs font-medium text-primary">
            {preview.title}
          </span>
        </span>
      ) : null}
    </div>
  );
}

export function CanvasDockNavigator({
  items,
  focusedIndex,
  label,
  onFocusIndex,
}: {
  items: readonly ScrubberItem[];
  focusedIndex: number;
  label: string;
  onFocusIndex: (index: number) => void;
}) {
  const messages = useCommaMessages();
  const n = items.length;
  const step = (dir: 1 | -1) => {
    const from = focusedIndex >= 0 ? focusedIndex : dir > 0 ? -1 : n;
    onFocusIndex((from + dir + n) % n);
  };
  return (
    <>
      <HudIconButton
        label={messages.whiteboard_prev_item()}
        icon={<ChevronLeftSmallIcon />}
        testId="whiteboard-prev-item"
        onPress={() => step(-1)}
      />
      <ItemScrubber
        items={items}
        focusedIndex={focusedIndex}
        label={label}
        onFocusIndex={onFocusIndex}
      />
      <span
        className="min-w-8 px-xs text-center text-xs font-medium text-secondary tabular-nums"
        data-testid="whiteboard-item-count"
      >
        {focusedIndex >= 0 ? `${focusedIndex + 1}/${n}` : n}
      </span>
      <HudIconButton
        label={messages.whiteboard_next_item()}
        icon={<ChevronRightSmallIcon />}
        testId="whiteboard-next-item"
        onPress={() => step(1)}
      />
    </>
  );
}

/** The dock's pill; the canvas stays clickable around it. */
export function CanvasDock({ children }: { children: ReactNode }) {
  return (
    <div
      className="pointer-events-none absolute inset-x-0 bottom-[14px] z-20 flex justify-center px-lg"
      data-theme={NAV_THEME}
    >
      <div
        className={cx(
          "pointer-events-auto flex h-10 max-w-full items-center gap-px rounded-full p-xs",
          navSurfaceClasses
        )}
        data-testid="whiteboard-dock"
        onPointerDown={stopCanvasPointer}
      >
        {children}
      </div>
    </div>
  );
}

/** `100% ▴`: the zoom level, opening zoom in / out / 100% / fit. */
export function ZoomMenuButton({
  zoomPercent,
  labelRef,
  onZoomIn,
  onZoomOut,
  onZoomReset,
  onFit,
  portalScopeId,
}: {
  zoomPercent: number;
  labelRef: { current: HTMLSpanElement | null };
  onZoomIn: () => void;
  onZoomOut: () => void;
  onZoomReset: () => void;
  onFit: () => void;
  portalScopeId?: string | undefined;
}) {
  const messages = useCommaMessages();
  return (
    <MenuTrigger>
      <Button
        hierarchy="tertiary-gray"
        size="normal"
        iconTrailing={<ChevronTopSmallIcon />}
        aria-label={messages.whiteboard_zoom_reset()}
        className="min-w-16 justify-center gap-xxs rounded-lg ps-md pe-sm text-xs font-medium text-secondary tabular-nums"
        data-testid="whiteboard-zoom-menu"
      >
        <span ref={labelRef}>{zoomPercent}%</span>
      </Button>
      <MenuPopover
        placement="top end"
        offset={10}
        data-theme={NAV_THEME}
        data-whiteboard-portal={portalScopeId}
      >
        <Menu
          aria-label={messages.whiteboard_zoom_reset()}
          className="w-44"
          onAction={(key) => {
            if (key === "zoom-in") onZoomIn();
            else if (key === "zoom-out") onZoomOut();
            else if (key === "zoom-reset") onZoomReset();
            else if (key === "fit") onFit();
          }}
        >
          <MenuItem
            id="zoom-in"
            icon={<PlusSmallIcon />}
            textValue={messages.whiteboard_zoom_in()}
          >
            {messages.whiteboard_zoom_in()}
          </MenuItem>
          <MenuItem
            id="zoom-out"
            icon={<MinusSmallIcon />}
            textValue={messages.whiteboard_zoom_out()}
          >
            {messages.whiteboard_zoom_out()}
          </MenuItem>
          <MenuItem
            id="zoom-reset"
            icon={<span className="text-[10px] font-semibold tabular-nums">1:1</span>}
            textValue={messages.whiteboard_zoom_reset()}
          >
            {messages.whiteboard_zoom_reset()}
          </MenuItem>
          <MenuSeparator />
          <MenuItem
            id="fit"
            icon={<FullScreenIcon />}
            textValue={messages.whiteboard_fit_view()}
          >
            {messages.whiteboard_fit_view()}
          </MenuItem>
        </Menu>
      </MenuPopover>
    </MenuTrigger>
  );
}

// ---------------------------------------------------------------------------
// Canvas background picker
// ---------------------------------------------------------------------------

const HEX_INPUT_REGEX = /^#?([0-9a-fA-F]{6})$/;

function swatchRingStyle(hex: string, selected: boolean) {
  const hairline = isDarkCanvasBackground(hex)
    ? "inset 0 0 0 0.5px var(--color-alpha-white-20)"
    : "inset 0 0 0 0.5px var(--color-alpha-black-20)";
  return {
    backgroundColor: hex,
    boxShadow: selected
      ? `${hairline}, 0 0 0 2px var(--color-bg-popup-secondary), 0 0 0 3.5px var(--color-text-primary)`
      : hairline,
  };
}

const HUE_SPECTRUM =
  "linear-gradient(to right, #FF0000 0%, #FFFF00 16.67%, #00FF00 33.33%, #00FFFF 50%, #0000FF 66.67%, #FF00FF 83.33%, #FF0000 100%)";

/** Keeps the hue (and saturation) a gray or black color cannot carry. */
function hsvFor(hex: string, previous: HsvColor): HsvColor {
  const next = hexToHsv(hex);
  if (next.v === 0) return { ...previous, v: 0 };
  if (next.s === 0) return { h: previous.h, s: 0, v: next.v };
  return next;
}

/**
 * Pointer dragging on a box: reports the pointer as fractions of the box,
 * clamped to [0, 1], while pressed; `onEnd` runs once on release.
 */
function useBoxDrag(
  onMove: (fx: number, fy: number) => void,
  onEnd: () => void
): {
  dragging: boolean;
  handlers: {
    onPointerDown: (e: ReactPointerEvent<HTMLElement>) => void;
    onPointerMove: (e: ReactPointerEvent<HTMLElement>) => void;
    onPointerUp: (e: ReactPointerEvent<HTMLElement>) => void;
    onPointerCancel: (e: ReactPointerEvent<HTMLElement>) => void;
  };
} {
  const [dragging, setDragging] = useState(false);
  const activeRef = useRef(false);
  const report = (e: ReactPointerEvent<HTMLElement>) => {
    const r = e.currentTarget.getBoundingClientRect();
    const fx = r.width > 0 ? (e.clientX - r.left) / r.width : 0;
    const fy = r.height > 0 ? (e.clientY - r.top) / r.height : 0;
    onMove(Math.min(1, Math.max(0, fx)), Math.min(1, Math.max(0, fy)));
  };
  const finish = (e: ReactPointerEvent<HTMLElement>) => {
    if (!activeRef.current) return;
    activeRef.current = false;
    setDragging(false);
    try {
      if (e.currentTarget.hasPointerCapture(e.pointerId)) {
        e.currentTarget.releasePointerCapture(e.pointerId);
      }
    } catch {
      // Synthetic pointers may not support capture
    }
    onEnd();
  };
  return {
    dragging,
    handlers: {
      onPointerDown: (e) => {
        if (e.button !== 0) return;
        e.preventDefault();
        try {
          e.currentTarget.setPointerCapture(e.pointerId);
        } catch {
          // Synthetic pointers may not support capture
        }
        activeRef.current = true;
        setDragging(true);
        report(e);
      },
      onPointerMove: (e) => {
        if (activeRef.current) report(e);
      },
      onPointerUp: finish,
      onPointerCancel: finish,
    },
  };
}

/** Round handle of the color controls; it grows a little while held. */
function ColorHandle({
  color,
  dragging,
  style,
  testId,
}: {
  color: string;
  dragging: boolean;
  style: CSSProperties;
  testId?: string | undefined;
}) {
  return (
    <span
      aria-hidden
      data-testid={testId}
      className={cx(
        "absolute size-3.5 -translate-x-1/2 -translate-y-1/2 cursor-grab rounded-full border-2 border-white shadow-[0_0_0_0.5px_rgba(0,0,0,0.28),0_1px_3px_rgba(0,0,0,0.35)] transition-transform duration-[var(--motion-duration-feedback-out)] active:cursor-grabbing",
        dragging && "scale-125"
      )}
      style={{ ...style, backgroundColor: color }}
    />
  );
}

export function CanvasBackgroundPicker({
  background,
  theme,
  onChange,
  onPreview,
  portalScopeId,
}: {
  background: WhiteboardBackground;
  theme: "light" | "dark";
  onChange: (background: WhiteboardBackground) => void;
  /** Draws a color without saving it while a control is dragged; `null` drops it. */
  onPreview: (background: string | null) => void;
  portalScopeId?: string | undefined;
}) {
  const messages = useCommaMessages();
  const resolved = resolveCanvasBackground(background, theme).toUpperCase();
  const [draft, setDraft] = useState(resolved);
  const [hovered, setHovered] = useState<WhiteboardBackgroundPreset | null>(null);
  const [hsv, setHsv] = useState<HsvColor>(() => hexToHsv(resolved));
  const liveHexRef = useRef(resolved);
  useEffect(() => {
    setDraft(resolved);
    liveHexRef.current = resolved;
    setHsv((prev) =>
      hsvToHex(prev).toUpperCase() === resolved ? prev : hsvFor(resolved, prev)
    );
  }, [resolved]);

  const applyLive = (next: HsvColor) => {
    setHsv(next);
    const hex = hsvToHex(next);
    liveHexRef.current = hex;
    setDraft(hex);
    onPreview(hex);
  };
  const commitLive = () => {
    const hex = liveHexRef.current;
    if (hex === resolved) onPreview(null);
    else onChange(hex as WhiteboardBackground);
  };
  const svDrag = useBoxDrag(
    (fx, fy) => applyLive({ h: hsv.h, s: fx, v: 1 - fy }),
    commitLive
  );
  const hueDrag = useBoxDrag(
    (fx) => applyLive({ h: Math.min(359.9, fx * 360), s: hsv.s, v: hsv.v }),
    commitLive
  );
  const pureHue = hsvToHex({ h: hsv.h, s: 1, v: 1 });
  const liveHex = hsvToHex(hsv);

  const presetName = (key: WhiteboardBackgroundPreset): string => {
    switch (key) {
      case "default":
        return messages.whiteboard_bg_default();
      case "white":
        return messages.whiteboard_bg_white();
      case "warm":
        return messages.whiteboard_bg_warm();
      case "cool":
        return messages.whiteboard_bg_cool();
      case "slate":
        return messages.whiteboard_bg_slate();
      case "charcoal":
        return messages.whiteboard_bg_charcoal();
    }
  };

  const selectedPreset = isWhiteboardBackgroundPreset(background) ? background : null;
  const caption = hovered
    ? presetName(hovered)
    : selectedPreset
      ? presetName(selectedPreset)
      : resolved;

  return (
    <DialogTrigger onOpenChange={(open) => !open && setHovered(null)}>
      <Tooltip content={messages.whiteboard_bg_title()} placement="top">
        <Button
          hierarchy="tertiary-gray"
          size="normal"
          iconOnly
          aria-label={messages.whiteboard_bg_title()}
          data-testid="whiteboard-bg-trigger"
          className="rounded-lg"
          iconLeading={
            <span
              aria-hidden
              className="block size-3.5 rounded-full"
              data-testid="whiteboard-bg-trigger-swatch"
              style={swatchRingStyle(resolved, false)}
            />
          }
        />
      </Tooltip>
      <MenuPopover
        className={cx(menuSurfaceClasses, "p-lg")}
        placement="top"
        offset={10}
        data-theme={NAV_THEME}
        data-whiteboard-portal={portalScopeId}
      >
        <AriaDialog
          aria-label={messages.whiteboard_bg_title()}
          className="flex flex-col gap-md outline-none"
          data-testid="whiteboard-bg-picker"
        >
          <div className="flex h-4 items-center justify-between gap-md">
            <span className="text-xs font-medium text-primary">
              {messages.whiteboard_bg_title()}
            </span>
            <span
              className="truncate text-xs text-tertiary tabular-nums"
              data-testid="whiteboard-bg-caption"
            >
              {caption}
            </span>
          </div>
          <RadioGroup
            aria-label={messages.whiteboard_bg_title()}
            className="flex w-full items-center justify-between gap-md"
            orientation="horizontal"
            value={selectedPreset ?? ""}
            onChange={(next) => {
              if (isWhiteboardBackgroundPreset(next)) onChange(next);
            }}
          >
            {WHITEBOARD_BG_PRESETS.map((preset) => {
              const hex = theme === "dark" ? preset.dark : preset.light;
              const isSelected = selectedPreset === preset.key;
              return (
                <Radio
                  key={preset.key}
                  value={preset.key}
                  aria-label={presetName(preset.key)}
                  data-testid={`whiteboard-bg-${preset.key}`}
                  className="size-6 shrink-0 cursor-pointer rounded-full outline-none transition-shadow duration-[var(--motion-duration-feedback-out)] data-[focus-visible]:outline-2 data-[focus-visible]:outline-offset-4 data-[focus-visible]:outline-border-brand"
                  style={swatchRingStyle(hex, isSelected)}
                  onHoverStart={() => setHovered(preset.key)}
                  onHoverEnd={() => setHovered(null)}
                />
              );
            })}
          </RadioGroup>
          <div className="flex flex-col gap-md">
            <div
              className="relative h-[116px] w-full cursor-crosshair touch-none"
              data-testid="whiteboard-bg-sv"
              {...svDrag.handlers}
            >
              <div
                aria-hidden
                className="pointer-events-none absolute inset-0 overflow-hidden rounded-lg shadow-[inset_0_0_0_0.5px_var(--color-alpha-white-20)]"
                style={{
                  background: `linear-gradient(to top, #000000, rgba(0, 0, 0, 0)), linear-gradient(to right, #FFFFFF, ${pureHue})`,
                }}
              />
              <ColorHandle
                color={liveHex}
                dragging={svDrag.dragging}
                testId="whiteboard-bg-sv-handle"
                style={{ left: `${hsv.s * 100}%`, top: `${(1 - hsv.v) * 100}%` }}
              />
            </div>
            <div
              className="relative h-3 w-full cursor-pointer touch-none"
              data-testid="whiteboard-bg-hue"
              {...hueDrag.handlers}
            >
              <div
                aria-hidden
                className="pointer-events-none absolute inset-0 overflow-hidden rounded-full shadow-[inset_0_0_0_0.5px_var(--color-alpha-white-20)]"
                style={{ background: HUE_SPECTRUM }}
              />
              <ColorHandle
                color={pureHue}
                dragging={hueDrag.dragging}
                testId="whiteboard-bg-hue-handle"
                style={{ left: `${(hsv.h / 360) * 100}%`, top: "50%" }}
              />
            </div>
          </div>
          <div className="border-t-[length:var(--border-width-0-5)] border-primary" />
          <div className="flex h-7 items-center gap-sm rounded-lg bg-quaternary/60 px-sm">
            <span
              aria-hidden
              className="block size-3.5 shrink-0 rounded-full"
              style={swatchRingStyle(
                HEX_INPUT_REGEX.test(draft)
                  ? `#${HEX_INPUT_REGEX.exec(draft)![1]}`
                  : resolved,
                false
              )}
            />
            <Input
              aria-label={messages.whiteboard_bg_title()}
              data-testid="whiteboard-bg-hex"
              className="min-w-0 flex-1 bg-transparent font-mono text-xs text-primary uppercase outline-none placeholder:text-placeholder"
              maxLength={7}
              placeholder="#RRGGBB"
              spellCheck={false}
              value={draft}
              onChange={(e) => {
                const next = e.target.value.trim();
                setDraft(next);
                const match = HEX_INPUT_REGEX.exec(next);
                if (match) onChange(`#${match[1]!.toUpperCase()}`);
              }}
              onBlur={() => setDraft(resolved)}
            />
          </div>
        </AriaDialog>
      </MenuPopover>
    </DialogTrigger>
  );
}
