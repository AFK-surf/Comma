import { useCommaMessages } from "@comma/i18n/react";
import {
  isSafeCirMediaSrc,
  isSafeCirPaint,
  isSafeCirSvgShape,
  isSafeHttpsUrl,
  liesUnderWords,
  parseViewBox,
  type CirClock,
  type CirSvgShape,
  type ViewSvgShape,
} from "@comma/chat-contract/dynamic-ui-view";
import { Button } from "@comma/ui/components/Button";
import {
  ArrowUpRightIcon,
  CheckIcon,
  ReloadIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { cx } from "@comma/ui/components/utils";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import type { FileSource } from "@comma/core-client";
import {
  useEffect,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
  type PointerEvent,
  type ReactNode,
} from "react";
import { useCommaUiThemeName } from "../../commaUiTheme";
import { useAvatarUrl } from "../../useProfileAvatarUrl";

const SEMANTIC_SVG_COLOR: Record<string, string> = {
  none: "none",
  neutral: "color-mix(in srgb, var(--color-text-primary) 86%, transparent)",
  muted: "color-mix(in srgb, var(--color-text-primary) 40%, transparent)",
  brand: "var(--dv-accent)",
  accent: "var(--dv-accent)",
  info: "var(--color-blue-500)",
  success: "var(--color-fg-success-primary)",
  warning: "var(--color-fg-warning-primary)",
  error: "var(--color-fg-error-primary)",
  fg: "var(--color-text-primary)",
  "fg-primary": "var(--color-text-primary)",
  "fg-secondary": "var(--color-text-secondary)",
  "fg-muted": "var(--color-text-tertiary)",
  "fg-tertiary": "var(--color-text-tertiary)",
  bg: "var(--color-bg-primary)",
  "bg-primary": "var(--color-bg-primary)",
  "bg-secondary": "var(--color-bg-secondary)",
};

function resolveCirPaint(
  light: string | undefined,
  dark: string | undefined,
  isDark: boolean,
  fallback: string
): string {
  const chosen = isDark && dark && isSafeCirPaint(dark) ? dark : light;
  if (!chosen || !isSafeCirPaint(chosen)) return fallback;
  return SEMANTIC_SVG_COLOR[chosen] ?? chosen;
}

function quantizeClockMs(ms: number, mode: CirClock | undefined): number {
  if (mode === "1s") return Math.floor(ms / 1000) * 1000;
  if (mode === "1m") return Math.floor(ms / 60_000) * 60_000;
  return ms;
}

/**
 * Quantized wall-clock `$now` hook driven by `@comma/ui/clock`:
 * - `"none"`: 0 timers, reads `uiClock.now()` once.
 * - `"1m"`: quantized to minute boundary, aligned tick every 60s.
 * - `"1s"`: quantized to second boundary, tick every 1s.
 */
export function useCirClock(mode: CirClock | undefined, refreshKey?: unknown): number {
  const [now, setNow] = useState(() => quantizeClockMs(uiClock.now(), mode));

  useEffect(() => {
    if (!mode || mode === "none") {
      setNow(quantizeClockMs(uiClock.now(), mode));
      return undefined;
    }
    const stepMs = mode === "1s" ? 1000 : 60_000;
    const current = uiClock.now();
    setNow(quantizeClockMs(current, mode));
    const rem = stepMs - (current % stepMs);
    let intervalCancel: CancelUiTimer | undefined;
    const timeoutCancel = uiClock.after(rem, () => {
      setNow(quantizeClockMs(uiClock.now(), mode));
      intervalCancel = uiClock.every(stepMs, () => {
        setNow(quantizeClockMs(uiClock.now(), mode));
      });
    });
    return () => {
      timeoutCancel();
      intervalCancel?.();
    };
  }, [mode, refreshKey]);

  return now;
}

/** The shape as a view tree names it, for the geometry both share. */
const viewShape = (shape: CirSvgShape) =>
  ({ ...shape, type: shape.type.toLowerCase(), fill: true }) as unknown as ViewSvgShape;

function renderSvgShape(
  shape: CirSvgShape,
  idx: number,
  siblings: readonly CirSvgShape[],
  isDark: boolean
): ReactNode {
  const rawFill = resolveCirPaint(shape.fill, shape.darkFill, isDark, "none");
  const isTextShape = shape.type === "Text";
  const hasExplicitHexFill = Boolean(
    (isDark && shape.darkFill?.startsWith("#")) || shape.fill?.startsWith("#")
  );
  const fill =
    !isTextShape &&
    shape.tone &&
    rawFill !== "none" &&
    !hasExplicitHexFill &&
    liesUnderWords(viewShape(shape), siblings.map(viewShape))
      ? `color-mix(in srgb, ${rawFill} 10%, transparent)`
      : rawFill;
  const stroke = resolveCirPaint(shape.stroke, shape.darkStroke, isDark, "none");
  const common = {
    fill,
    stroke,
    fillRule: shape.fillRule,
    strokeWidth: shape.strokeWidth ?? 1.5,
    strokeLinecap: shape.strokeLinecap ?? ("round" as const),
    strokeLinejoin: shape.strokeLinejoin ?? ("round" as const),
    strokeDasharray: shape.strokeDasharray,
    vectorEffect: "non-scaling-stroke" as const,
    opacity: shape.opacity,
  };

  switch (shape.type) {
    case "G":
      return (
        <g key={idx} transform={shape.transform} opacity={shape.opacity}>
          {shape.children.map((child, cIdx) =>
            renderSvgShape(child, cIdx, shape.children, isDark)
          )}
        </g>
      );
    case "Path":
      return <path key={idx} d={shape.d} {...common} />;
    case "Circle":
      return <circle key={idx} cx={shape.cx} cy={shape.cy} r={shape.r} {...common} />;
    case "Rect":
      return (
        <rect
          key={idx}
          x={shape.x}
          y={shape.y}
          width={shape.width}
          height={shape.height}
          rx={shape.rx}
          ry={shape.ry}
          {...common}
        />
      );
    case "Line":
      return (
        <line
          key={idx}
          x1={shape.x1}
          y1={shape.y1}
          x2={shape.x2}
          y2={shape.y2}
          {...common}
        />
      );
    case "Polyline":
      return <polyline key={idx} points={shape.points} {...common} />;
    case "Polygon":
      return <polygon key={idx} points={shape.points} {...common} />;
    case "Text":
      return (
        <text
          key={idx}
          x={shape.x}
          y={shape.y}
          textAnchor={shape.anchor ?? "start"}
          fontSize={shape.size ?? 10}
          fill={fill === "none" ? SEMANTIC_SVG_COLOR.neutral : fill}
          opacity={shape.opacity}
          className="font-sans tabular-nums"
        >
          {shape.text}
        </text>
      );
  }
}

/** CIR v1 `<Svg>` with decoupled fill/stroke, dark overrides, `evenodd`, and `<G>` groups. */
export function CirSvgView({
  viewBox,
  width,
  height,
  ariaLabel,
  shapes,
}: {
  viewBox: string;
  width?: number | undefined;
  height?: number | undefined;
  ariaLabel?: string | undefined;
  shapes: readonly CirSvgShape[];
}) {
  const isDark = useCommaUiThemeName() === "Dark mode";
  const box = parseViewBox(viewBox);
  if (!box) return null;
  const budget = { count: 0 };
  const safeShapes = shapes.filter((sh) => isSafeCirSvgShape(sh, budget, 0));
  const style: CSSProperties = {
    aspectRatio: `${box[2]} / ${box[3]}`,
    ...(width !== undefined ? { width } : {}),
    ...(height !== undefined ? { height } : {}),
  };
  return (
    <div className="flex min-w-0 items-center justify-center">
      <svg
        viewBox={box.join(" ")}
        // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- vector graphic read out by label.
        role="img"
        aria-label={ariaLabel}
        className="h-auto max-h-72 w-full overflow-visible"
        style={style}
      >
        {safeShapes.map((shape, idx) => renderSvgShape(shape, idx, safeShapes, isDark))}
      </svg>
    </div>
  );
}

/** Returns true for in-site signed CAS UI media paths that require authenticated core loading. */
export function isSignedCasUiMediaPath(src: string | undefined): src is string {
  return isSafeCirMediaSrc(src) && src.startsWith("/v1/comma/cas/ui/");
}

/**
 * Resolves a CIR media `src` for `<img>`:
 * - Public safe `https://` URLs pass through synchronously.
 * - Signed CAS UI paths (`/v1/comma/cas/ui/...`) are loaded through the client core's
 *   authenticated `files.read` channel (`{ source: "ui-cas-media", path }`) on both Web
 *   and Electron and exposed as a shared ref-counted `blob:` URL revoked on unmount.
 */
export function useCirMediaSrc(src: string | undefined): string | undefined {
  const isCas = isSignedCasUiMediaPath(src);
  const casSource = useMemo<FileSource | undefined>(
    () => (isCas ? { source: "ui-cas-media", path: src } : undefined),
    [isCas, src]
  );
  const casBlobUrl = useAvatarUrl(casSource);
  if (!isSafeCirMediaSrc(src)) return undefined;
  if (isCas) return casBlobUrl;
  return src;
}

/** CIR v1 `<Media>` anti-CLS fixed-aspect shell with safe same-origin/CAS/HTTPS src validation. */
export function CirMediaView({
  src,
  alt,
  caption,
  width,
  height,
  aspectRatio,
  tile,
  fills,
}: {
  src?: string | undefined;
  alt?: string | undefined;
  caption?: string | undefined;
  width?: number | undefined;
  height?: number | undefined;
  aspectRatio?: string | undefined;
  /** In a tile it is as wide as the tile at its own shape, 64 to 160 high, and lower where the tile has less. */
  tile?: boolean | undefined;
  /** It takes the height its tile has left, to the same bound. */
  fills?: boolean | undefined;
}) {
  const messages = useCommaMessages();
  const safeSrc = useCirMediaSrc(src);
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    setFailed(false);
  }, [safeSrc]);
  const ratio =
    aspectRatio ?? (width && height && height > 0 ? `${width} / ${height}` : "16 / 9");
  return (
    <figure
      className={cx(
        "m-0 flex min-w-0 flex-col gap-xs",
        tile ? "min-h-16 shrink" : "shrink-0",
        fills && "grow"
      )}
    >
      <div
        className={cx(
          "relative w-full overflow-hidden rounded-xl border-[0.5px] border-primary bg-tertiary",
          tile && "max-h-40 min-h-16",
          fills && "grow"
        )}
        style={{
          aspectRatio: ratio,
          ...(width && !tile ? { maxWidth: width } : {}),
        }}
      >
        {safeSrc && !failed ? (
          <img
            src={safeSrc}
            alt={alt ?? ""}
            width={width}
            height={height}
            loading="lazy"
            onError={() => setFailed(true)}
            className="absolute inset-0 size-full object-cover"
          />
        ) : (
          <div className="absolute inset-0 flex items-center justify-center px-md text-xs text-tertiary">
            {alt || messages.ui_media_preview()}
          </div>
        )}
      </div>
      {caption ? (
        <figcaption className="shrink-0 text-xs text-tertiary">{caption}</figcaption>
      ) : null}
    </figure>
  );
}

/** CIR v1 `<LinkCard>` with safe HTTPS link, fixed-dimension favicon/ogImage anti-CLS shell. */
export function CirLinkCardView({
  title,
  href,
  detail,
  domain,
  favicon,
  ogImage,
  compact,
  onOpenLink,
}: {
  title: string;
  href: string;
  detail?: string | undefined;
  domain?: string | undefined;
  favicon?: string | undefined;
  ogImage?: string | undefined;
  compact?: boolean | undefined;
  onOpenLink: (url: string) => void;
}) {
  if (!isSafeHttpsUrl(href)) return null;
  if (compact) {
    return (
      <a
        href={href}
        onClick={(e) => {
          e.preventDefault();
          onOpenLink(href);
        }}
        className="-mx-sm flex min-h-11 items-center justify-between gap-md rounded-lg px-sm py-xs text-primary no-underline hover:bg-secondary"
      >
        <span className="flex min-w-0 flex-col">
          <span className="text-sm font-medium">{title}</span>
          {detail ? <span className="text-xs text-tertiary">{detail}</span> : null}
        </span>
        <ArrowUpRightIcon aria-hidden className="size-4 shrink-0 text-fg-quaternary" />
      </a>
    );
  }
  const host =
    domain ??
    (() => {
      try {
        return new URL(href).hostname;
      } catch {
        return "";
      }
    })();
  const safeFavicon = isSafeCirMediaSrc(favicon) ? favicon : undefined;
  const safeOg = isSafeCirMediaSrc(ogImage) ? ogImage : undefined;
  return (
    <a
      href={href}
      onClick={(e) => {
        e.preventDefault();
        onOpenLink(href);
      }}
      className="flex min-w-0 items-center justify-between gap-md rounded-xl border-[0.5px] border-primary bg-secondary/50 px-md py-sm text-primary no-underline hover:bg-secondary"
    >
      <span className="flex min-w-0 flex-1 items-start gap-sm">
        <span className="mt-0.5 flex size-5 shrink-0 items-center justify-center overflow-hidden rounded-sm bg-tertiary text-micro font-semibold text-tertiary">
          {safeFavicon ? (
            <img
              src={safeFavicon}
              alt=""
              width={20}
              height={20}
              className="size-5 object-cover"
            />
          ) : (
            host.slice(0, 1).toUpperCase()
          )}
        </span>
        <span className="flex min-w-0 flex-col gap-xxs">
          <span className="truncate text-sm font-medium text-primary">{title}</span>
          {detail ? (
            <span className="line-clamp-2 text-xs text-tertiary">{detail}</span>
          ) : null}
          {host ? <span className="text-micro text-quaternary">{host}</span> : null}
        </span>
      </span>
      {safeOg ? (
        <span className="h-12 w-16 shrink-0 overflow-hidden rounded-md bg-tertiary">
          <img
            src={safeOg}
            alt=""
            width={64}
            height={48}
            className="size-full object-cover"
          />
        </span>
      ) : (
        <ArrowUpRightIcon aria-hidden className="size-4 shrink-0 text-fg-quaternary" />
      )}
    </a>
  );
}

/**
 * CIR v1 `<Diff>` supporting `split` (two-column compare) and `swipe`
 * (interactive curtain driven by CSS variable `--diff-pos` + `clip-path`).
 */
function toDiffPct(v: number | undefined): number {
  return typeof v === "number" && Number.isFinite(v)
    ? Math.max(0, Math.min(100, Math.round(v <= 1 ? v * 100 : v)))
    : 50;
}

export function CirSplitOrSwipeDiff({
  mode,
  title,
  beforeLabel,
  afterLabel,
  beforeNode,
  afterNode,
  initial,
  value,
  onChange,
}: {
  mode: "split" | "swipe";
  title?: string | undefined;
  beforeLabel?: string | undefined;
  afterLabel?: string | undefined;
  beforeNode: ReactNode;
  afterNode: ReactNode;
  initial?: number | undefined;
  value?: number | undefined;
  onChange?: ((nextRatio: number) => void) | undefined;
}) {
  const messages = useCommaMessages();
  const containerRef = useRef<HTMLDivElement>(null);
  const initPct = toDiffPct(value ?? initial);
  const [pos, setPos] = useState(initPct);
  const posRef = useRef(initPct);
  const controlledPct = value !== undefined ? toDiffPct(value) : undefined;
  const displayPos = controlledPct ?? pos;

  useEffect(() => {
    if (controlledPct !== undefined && controlledPct !== posRef.current) {
      posRef.current = controlledPct;
      setPos(controlledPct);
      if (containerRef.current) {
        containerRef.current.style.setProperty("--diff-pos", `${controlledPct}%`);
      }
    }
  }, [controlledPct]);

  const updateFromClientX = (clientX: number, commit: boolean) => {
    const box = containerRef.current?.getBoundingClientRect();
    if (!box || box.width <= 0) return;
    const pct = Math.max(
      0,
      Math.min(100, Math.round(((clientX - box.left) / box.width) * 100))
    );
    const changed = pct !== posRef.current;
    posRef.current = pct;
    if (containerRef.current) {
      containerRef.current.style.setProperty("--diff-pos", `${pct}%`);
    }
    if (commit) setPos(pct);
    if (changed) onChange?.(pct / 100);
  };

  const onPointerDown = (e: PointerEvent<HTMLDivElement>) => {
    e.currentTarget.setPointerCapture(e.pointerId);
    updateFromClientX(e.clientX, false);
  };
  const onPointerMove = (e: PointerEvent<HTMLDivElement>) => {
    if (!e.currentTarget.hasPointerCapture(e.pointerId)) return;
    updateFromClientX(e.clientX, false);
  };
  const onPointerUp = (e: PointerEvent<HTMLDivElement>) => {
    if (!e.currentTarget.hasPointerCapture(e.pointerId)) return;
    updateFromClientX(e.clientX, true);
  };
  const onPointerCancel = (e: PointerEvent<HTMLDivElement>) => {
    if (!e.currentTarget.hasPointerCapture(e.pointerId)) return;
    setPos(posRef.current);
  };

  if (mode === "split") {
    return (
      <div className="flex min-w-0 flex-col gap-xs" data-testid="cir-diff-split">
        {title ? (
          <span className="text-xs font-medium text-tertiary">{title}</span>
        ) : null}
        <div className="grid grid-cols-2 gap-sm">
          <div className="min-w-0 rounded-xl border-[0.5px] border-primary bg-secondary/40 p-md">
            {beforeLabel ? (
              <div className="mb-xs text-micro font-medium text-tertiary uppercase">
                {beforeLabel}
              </div>
            ) : null}
            {beforeNode}
          </div>
          <div className="min-w-0 rounded-xl border-[0.5px] border-primary bg-secondary/40 p-md">
            {afterLabel ? (
              <div className="mb-xs text-micro font-medium text-tertiary uppercase">
                {afterLabel}
              </div>
            ) : null}
            {afterNode}
          </div>
        </div>
      </div>
    );
  }

  return (
    <div className="flex min-w-0 flex-col gap-xs" data-testid="cir-diff-swipe">
      {title ? (
        <div className="flex items-center justify-between gap-sm text-xs text-tertiary">
          <span className="font-medium">{title}</span>
          <span className="tabular-nums">{displayPos}%</span>
        </div>
      ) : null}
      <div
        ref={containerRef}
        onPointerDown={onPointerDown}
        onPointerMove={onPointerMove}
        onPointerUp={onPointerUp}
        onPointerCancel={onPointerCancel}
        className="relative min-w-0 cursor-ew-resize overflow-hidden rounded-xl border-[0.5px] border-primary select-none"
        style={{ "--diff-pos": `${displayPos}%` } as CSSProperties}
      >
        <input
          type="range"
          min={0}
          max={100}
          value={displayPos}
          aria-label={title ?? messages.ui_comparison_slider()}
          onChange={(e) => {
            const pct = Math.max(0, Math.min(100, Number(e.target.value)));
            posRef.current = pct;
            setPos(pct);
            if (containerRef.current) {
              containerRef.current.style.setProperty("--diff-pos", `${pct}%`);
            }
            onChange?.(pct / 100);
          }}
          className="sr-only"
        />
        <div className="w-full p-md">{afterNode}</div>
        <div
          className="pointer-events-none absolute inset-0 bg-popup-secondary p-md"
          style={{ clipPath: "inset(0 calc(100% - var(--diff-pos, 50%)) 0 0)" }}
        >
          {beforeNode}
        </div>
        <div
          aria-hidden
          className="pointer-events-none absolute inset-y-0 w-[2px] bg-[var(--color-text-primary)]"
          style={{ left: "var(--diff-pos, 50%)" }}
        >
          <span className="absolute top-1/2 left-1/2 flex size-6 -translate-1/2 items-center justify-center rounded-full border border-primary bg-popup-secondary text-micro font-semibold text-primary shadow-xs">
            ↔
          </span>
        </div>
      </div>
    </div>
  );
}

/** CIR v1 `<Input>` local instant filter/search input with optional `clearable`. */
export function CirInputView({
  value,
  placeholder,
  label,
  clearable = true,
  onChange,
}: {
  value: string;
  placeholder?: string | undefined;
  label?: string | undefined;
  clearable?: boolean | undefined;
  onChange: (next: string) => void;
}) {
  const messages = useCommaMessages();
  return (
    <div className="flex min-w-0 flex-col gap-xxs">
      {label ? <span className="text-xs text-tertiary">{label}</span> : null}
      <div className="relative flex min-w-0 items-center">
        <input
          type="text"
          value={value}
          placeholder={placeholder}
          aria-label={label ?? placeholder ?? messages.tasks_filter()}
          onChange={(e) => onChange(e.target.value)}
          className={cx(
            "h-8 w-full min-w-0 rounded-lg border border-primary bg-primary px-sm text-sm text-primary outline-none placeholder:text-quaternary focus:border-[var(--color-text-primary)]",
            clearable && value.length > 0 && "pr-7"
          )}
        />
        {clearable && value.length > 0 ? (
          <button
            type="button"
            aria-label={messages.ui_clear()}
            onClick={() => onChange("")}
            className="absolute right-1.5 flex size-5 cursor-pointer items-center justify-center rounded-full border-0 bg-transparent text-tertiary hover:bg-tertiary hover:text-primary"
          >
            <XIcon className="size-3.5" />
          </button>
        ) : null}
      </div>
    </div>
  );
}

/** CIR v1 `<Clock>` displaying quantized `$now` cleanly with tabular numerals. */
export function CirClockView({
  nowMs,
  locale,
  timeZone,
  showSeconds,
  label,
}: {
  nowMs: number;
  locale: string;
  timeZone?: string | undefined;
  showSeconds?: boolean | undefined;
  label?: string | undefined;
}) {
  let formatted = "";
  try {
    formatted = new Intl.DateTimeFormat(locale || undefined, {
      timeZone: timeZone || undefined,
      hour: "2-digit",
      minute: "2-digit",
      ...(showSeconds ? { second: "2-digit" } : {}),
    }).format(nowMs);
  } catch {
    formatted = "";
  }
  return (
    <div className="flex items-baseline justify-between gap-md">
      {label ? <span className="text-xs text-tertiary">{label}</span> : null}
      <time
        dateTime={new Date(nowMs).toISOString()}
        className="font-mono text-sm font-medium text-primary tabular-nums"
      >
        {formatted}
      </time>
    </div>
  );
}

/** Button supporting 1.8s `Copied` feedback on `copy` handlers via `uiClock`. */
export function CirActionButton({
  label,
  className,
  isRefreshing = false,
  onPress,
}: {
  label: string;
  className: string;
  isRefreshing?: boolean | undefined;
  onPress: () => Promise<boolean> | boolean;
}) {
  const messages = useCommaMessages();
  const [copied, setCopied] = useState(false);
  const timerRef = useRef<CancelUiTimer | undefined>(undefined);
  const mountedRef = useRef(true);
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      timerRef.current?.();
    };
  }, []);

  const markCopied = () => {
    if (!mountedRef.current) return;
    setCopied(true);
    timerRef.current?.();
    timerRef.current = uiClock.after(1800, () => {
      if (mountedRef.current) setCopied(false);
    });
  };

  return (
    <Button
      data-refreshing={isRefreshing ? "true" : undefined}
      hierarchy="secondary-gray"
      isDisabled={isRefreshing}
      isPending={isRefreshing}
      size="medium"
      className={cx(className, isRefreshing && "relative cursor-not-allowed")}
      onPress={() => {
        if (isRefreshing) return;
        const res = onPress();
        if (typeof res === "boolean") {
          if (res) markCopied();
        } else {
          void res.then((ok) => {
            if (ok) markCopied();
          });
        }
      }}
    >
      {isRefreshing ? (
        <span
          aria-busy="true"
          className="relative inline-flex items-center justify-center"
        >
          <span className="opacity-0">{label}</span>
          <span
            aria-hidden
            className="comma-widget-button-refreshing pointer-events-none absolute inset-0 flex items-center justify-center"
          >
            <ReloadIcon className="size-3.5" />
          </span>
        </span>
      ) : copied ? (
        <span className="inline-flex items-center gap-xs">
          <CheckIcon aria-hidden className="size-3.5" />
          {messages.chat_copied()}
        </span>
      ) : (
        label
      )}
    </Button>
  );
}

/** Lightweight pulsing skeleton bar shown at the tail while `streaming: true`. */
export function CirStreamingTail() {
  return (
    <div
      data-testid="cir-streaming-tail"
      aria-busy="true"
      className="mt-xs flex items-center gap-xs"
    >
      <span className="h-1.5 w-20 animate-pulse rounded-full bg-[color-mix(in_srgb,var(--color-text-primary)_14%,transparent)]" />
      <span className="h-1.5 w-10 animate-pulse rounded-full bg-[color-mix(in_srgb,var(--color-text-primary)_8%,transparent)]" />
    </div>
  );
}
