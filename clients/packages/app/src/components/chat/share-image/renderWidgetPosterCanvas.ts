import { uiClock } from "@comma/ui/clock";
import {
  chartDomain,
  evaluateWhen,
  figureWords,
  formatFiniteNumber,
  interpolateTemplate,
  isDeclarativeViewPayload,
  isSafeHttpsUrl,
  isSafeSvgShape,
  parseViewBox,
  partTone,
  readState,
  resolveNumericValue,
  sanitizeState,
  type DeclarativeUiPayload,
  type ViewNode,
  type ViewSize,
  type ViewState,
  type ViewTone,
} from "@comma/chat-contract/dynamic-ui-view";
import {
  deriveSpaceChromeTokens,
  plainSpaceTheme,
  type SpaceAppearance,
  type SpaceChromeTokens,
  type SpaceTheme,
} from "../../home/theme/spaceThemeMath";
import {
  drawShareLockup,
  drawShareTrackedText,
  SHARE_COLUMN,
  SHARE_CONTENT_WIDTH,
  SHARE_FOOTER_CHROME,
  SHARE_FOOTER_GAP,
  SHARE_GUTTER,
  SHARE_HEADER_BASELINE,
  SHARE_MARGIN,
  SHARE_MONO_STACK,
  SHARE_PAGE_WIDTH,
  SHARE_PLATE_HEIGHT,
  SHARE_PLATE_RIGHT,
  SHARE_PLATE_X,
  SHARE_QR_SIDE,
  SHARE_SANS_STACK,
  shareCardQrRects,
  shareRoundedRectPath,
  useShareUnhintedText,
  wrapSharePlainText,
  type ShareCardDimensions,
} from "./renderShareCardCanvas";
import { drawShareQr, type ShareQrMatrix } from "./shareQrCode";

export type WidgetPosterSize = "small" | "medium" | "large";

export interface WidgetPosterMeetingItem {
  readonly id: string;
  readonly title: string;
  readonly timeLabel?: string | undefined;
  readonly meta?: string | undefined;
  readonly attendeeNames?: readonly string[] | undefined;
  readonly attendeeAvatars?: readonly (string | undefined)[] | undefined;
}

export interface WidgetPosterCollabItem {
  readonly id: string;
  readonly title: string;
  readonly meta?: string | undefined;
  readonly status: "invited" | "in_progress" | "needs_review" | "active";
  readonly names?: readonly string[] | undefined;
}

export interface WidgetPosterPayload {
  readonly id: string;
  readonly kind: "declarative" | "meetings" | "collabs" | "loop";
  readonly title: string;
  readonly size: WidgetPosterSize;
  readonly spaceName?: string | undefined;
  readonly theme?: SpaceTheme | undefined;
  readonly systemAppearance?: SpaceAppearance | undefined;
  readonly declarative?:
    | {
        readonly payload: DeclarativeUiPayload | Readonly<Record<string, unknown>>;
        readonly answers?: ViewState | Readonly<Record<string, unknown>> | undefined;
        readonly iconUrl?: string | undefined;
      }
    | undefined;
  readonly meetings?:
    | {
        readonly items: readonly WidgetPosterMeetingItem[];
        readonly emptyText: string;
      }
    | undefined;
  readonly collabs?:
    | {
        readonly items: readonly WidgetPosterCollabItem[];
        readonly emptyText: string;
      }
    | undefined;
  readonly loop?:
    | {
        readonly summary: string;
        readonly statusText: string;
        readonly failed?: boolean | undefined;
      }
    | undefined;
}

export interface WidgetPosterRenderOptions {
  readonly poster: WidgetPosterPayload;
  readonly dateLabel: string;
  readonly iosQr: ShareQrMatrix | null;
  readonly androidQr: ShareQrMatrix | null;
  readonly fontFamily?: string | undefined;
  /** Output DPI multiplier. Defaults to 3 (1320px wide PNG). */
  readonly scale?: number | undefined;
  /** Pre-loaded CORS-safe images keyed by URL. */
  readonly loadedImages?: ReadonlyMap<string, HTMLImageElement> | undefined;
}

/* ---- Geometry & Palette --------------------------------------------------- */

const CARD_RADIUS = 22;
const REGULAR_CARD_SIDE = 248;
const LARGE_CARD_MIN_HEIGHT = 192;
const LARGE_CARD_MAX_HEIGHT = 360;
const CARD_PAD = 18;
const MIN_POSTER_HEIGHT = 520;
const MAX_POSTER_HEIGHT = 760;

interface PosterPalette {
  readonly isDark: boolean;
  readonly themed: boolean;
  readonly paper: string;
  readonly paperRight: string | null;
  readonly paperFoot: string | null;
  readonly ink: string;
  readonly inkSecondary: string;
  readonly meta: string;
  readonly card: string;
  readonly cardBorder: string;
  readonly well: string;
  readonly rule: string;
  readonly accent: string;
  readonly plate: string;
  readonly plateBorder: string;
  readonly qrInk: string;
}

const TONE_LIGHT: Record<ViewTone, { fg: string; bg: string }> = {
  neutral: { fg: "#4A4C50", bg: "rgba(26, 27, 30, 0.06)" },
  brand: { fg: "#C84B24", bg: "rgba(217, 78, 40, 0.11)" },
  info: { fg: "#1D4ED8", bg: "rgba(37, 99, 235, 0.10)" },
  success: { fg: "#15803D", bg: "rgba(22, 163, 74, 0.10)" },
  warning: { fg: "#B45309", bg: "rgba(217, 119, 6, 0.11)" },
  error: { fg: "#B91C1C", bg: "rgba(220, 38, 38, 0.10)" },
};

const TONE_DARK: Record<ViewTone, { fg: string; bg: string }> = {
  neutral: { fg: "#C8CBD2", bg: "rgba(255, 255, 255, 0.09)" },
  brand: { fg: "#F27B57", bg: "rgba(242, 123, 87, 0.16)" },
  info: { fg: "#60A5FA", bg: "rgba(96, 165, 250, 0.16)" },
  success: { fg: "#4ADE80", bg: "rgba(74, 222, 128, 0.15)" },
  warning: { fg: "#FBBF24", bg: "rgba(251, 191, 36, 0.15)" },
  error: { fg: "#F87171", bg: "rgba(248, 113, 113, 0.16)" },
};

const AVATAR_SWATCHES = [
  "#3B82F6",
  "#10B981",
  "#8B5CF6",
  "#F59E0B",
  "#EC4899",
  "#06B6D4",
  "#6366F1",
] as const;

function hashString(input: string): number {
  let h = 2166136261;
  for (let i = 0; i < input.length; i += 1) {
    h ^= input.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return h >>> 0;
}

function avatarSwatch(name: string): string {
  return AVATAR_SWATCHES[hashString(name) % AVATAR_SWATCHES.length]!;
}

function initialsOf(name: string): string {
  const parts = name.trim().split(/\s+/).filter(Boolean);
  if (parts.length === 0) return "?";
  if (parts.length === 1)
    return Array.from(parts[0]!).slice(0, 2).join("").toUpperCase();
  return `${Array.from(parts[0]!)[0] ?? ""}${Array.from(parts.at(-1)!)[0] ?? ""}`.toUpperCase();
}

export function resolvePosterPalette(
  theme: SpaceTheme | undefined,
  systemAppearance: SpaceAppearance = "light"
): PosterPalette {
  const activeTheme = theme ?? plainSpaceTheme;
  const tokens: SpaceChromeTokens = deriveSpaceChromeTokens(
    activeTheme,
    systemAppearance
  );
  const themed = activeTheme.points.length > 0;
  const isDark = tokens.isDark;

  if (!themed) {
    return isDark
      ? {
          isDark: true,
          themed: false,
          paper: "#141518",
          paperRight: null,
          paperFoot: null,
          ink: "#F4F5F7",
          inkSecondary: "#B5B8BF",
          meta: "#878B94",
          card: "#1E2025",
          cardBorder: "rgba(255, 255, 255, 0.10)",
          well: "rgba(255, 255, 255, 0.06)",
          rule: "rgba(255, 255, 255, 0.09)",
          accent: "#F06A42",
          plate: "#1E2025",
          plateBorder: "rgba(255, 255, 255, 0.10)",
          qrInk: "#F4F5F7",
        }
      : {
          isDark: false,
          themed: false,
          paper: "#F5F5F5",
          paperRight: null,
          paperFoot: null,
          ink: "#1A1B1E",
          inkSecondary: "#4A4C50",
          meta: "#7F8286",
          card: "#FFFFFF",
          cardBorder: "rgba(26, 27, 30, 0.08)",
          well: "rgba(26, 27, 30, 0.04)",
          rule: "rgba(26, 27, 30, 0.08)",
          accent: "#D94E28",
          plate: "#FFFFFF",
          plateBorder: "rgba(26, 27, 30, 0.08)",
          qrInk: "#1A1B1E",
        };
  }

  return {
    isDark,
    themed: true,
    paper: tokens.ground,
    paperRight: tokens.right,
    paperFoot: tokens.foot,
    ink: tokens.fg,
    inkSecondary: tokens.fgSecondary,
    meta: tokens.fgMuted,
    card: tokens.card,
    cardBorder: tokens.line,
    well: isDark ? "rgba(255, 255, 255, 0.06)" : "rgba(26, 27, 30, 0.04)",
    rule: tokens.line,
    accent: isDark ? "#F06A42" : "#D94E28",
    plate: isDark ? tokens.card : "#FFFFFF",
    plateBorder: isDark ? tokens.line : "rgba(26, 27, 30, 0.08)",
    qrInk: isDark ? "#F4F5F7" : "#1A1B1E",
  };
}

/* ---- Single-source Poster Background Presets & Custom Color -> SpaceTheme -- */

export interface PosterBgPreset {
  id: string;
  label: string;
  theme: SpaceTheme;
}

function posterWheelPlace(degrees: number, radius: number): { x: number; y: number } {
  const rad = (degrees * Math.PI) / 180;
  const r = Math.max(0, Math.min(1, radius));
  return {
    x: Math.max(0, Math.min(1, 0.5 + 0.5 * r * Math.cos(rad))),
    y: Math.max(0, Math.min(1, 0.5 + 0.5 * r * Math.sin(rad))),
  };
}

/** Curated poster background presets expressed strictly as SpaceTheme values (zero duplicate color engine). */
export const POSTER_BG_PRESETS: readonly PosterBgPreset[] = [
  {
    id: "paper",
    label: "Paper",
    theme: { mode: "light", points: [], intensity: 0.4, grain: 0 },
  },
  {
    id: "ink",
    label: "Ink",
    theme: { mode: "dark", points: [], intensity: 0.4, grain: 0 },
  },
  {
    id: "glacier",
    label: "Glacier",
    theme: {
      mode: "light",
      points: [posterWheelPlace(205, 0.5), posterWheelPlace(232, 0.14)],
      intensity: 0.38,
      grain: 0,
    },
  },
  {
    id: "clay",
    label: "Clay",
    theme: {
      mode: "light",
      points: [posterWheelPlace(18, 0.55), posterWheelPlace(38, 0.18)],
      intensity: 0.4,
      grain: 0,
    },
  },
  {
    id: "wisteria",
    label: "Wisteria",
    theme: {
      mode: "light",
      points: [posterWheelPlace(272, 0.45), posterWheelPlace(325, 0.36)],
      intensity: 0.4,
      grain: 0,
    },
  },
  {
    id: "midnight",
    label: "Midnight",
    theme: {
      mode: "dark",
      points: [posterWheelPlace(224, 0.7), posterWheelPlace(250, 0.4)],
      intensity: 0.46,
      grain: 0,
    },
  },
  {
    id: "aurora",
    label: "Aurora",
    theme: {
      mode: "dark",
      points: [
        posterWheelPlace(165, 0.44),
        posterWheelPlace(285, 0.42),
        posterWheelPlace(215, 0.46),
      ],
      intensity: 0.4,
      grain: 0,
    },
  },
];

function srgbToLinear(c: number): number {
  return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
}

/**
 * Convert any `#RGB` or `#RRGGBB` hex color into a contrast-safe `SpaceTheme`
 * so `deriveSpaceChromeTokens` automatically guarantees legible ink, lockup, and card polarity.
 */
export function hexToSpaceTheme(hex: string): SpaceTheme | null {
  const cleaned = hex.trim().replace(/^#/, "");
  let rByte: number;
  let gByte: number;
  let bByte: number;
  if (/^[0-9a-fA-F]{3}$/.test(cleaned)) {
    rByte = Number.parseInt(cleaned[0]! + cleaned[0]!, 16);
    gByte = Number.parseInt(cleaned[1]! + cleaned[1]!, 16);
    bByte = Number.parseInt(cleaned[2]! + cleaned[2]!, 16);
  } else if (/^[0-9a-fA-F]{6}$/.test(cleaned)) {
    rByte = Number.parseInt(cleaned.slice(0, 2), 16);
    gByte = Number.parseInt(cleaned.slice(2, 4), 16);
    bByte = Number.parseInt(cleaned.slice(4, 6), 16);
  } else {
    return null;
  }

  const r = rByte / 255;
  const g = gByte / 255;
  const b = bByte / 255;
  const luminance =
    0.2126 * srgbToLinear(r) + 0.7152 * srgbToLinear(g) + 0.0722 * srgbToLinear(b);
  const mode: "light" | "dark" = luminance < 0.22 ? "dark" : "light";

  const max = Math.max(r, g, b);
  const min = Math.min(r, g, b);
  const delta = max - min;
  const l = (max + min) / 2;
  const sat = delta === 0 ? 0 : delta / (1 - Math.abs(2 * l - 1));

  // Near-achromatic white/grey/black -> pure neutral Paper or Ink for WCAG AAA contrast.
  if (sat < 0.06) {
    return { mode, points: [], intensity: 0.4, grain: 0 };
  }

  let hueDeg = 0;
  if (max === r) hueDeg = ((g - b) / delta + (g < b ? 6 : 0)) * 60;
  else if (max === g) hueDeg = ((b - r) / delta + 2) * 60;
  else hueDeg = ((r - g) / delta + 4) * 60;

  const radius = Math.max(0.18, Math.min(0.86, 0.18 + sat * 0.68));
  const intensity = Math.max(0.32, Math.min(0.74, 0.32 + sat * 0.42));
  return {
    mode,
    points: [posterWheelPlace(hueDeg, radius)],
    intensity,
    grain: 0,
  };
}

/** Derive a swatch CSS background directly from `resolvePosterPalette` (single source of truth). */
export function swatchBackgroundCss(
  theme: SpaceTheme | undefined,
  systemAppearance: "light" | "dark"
): string {
  const palette = resolvePosterPalette(theme, systemAppearance);
  if (palette.paperFoot && palette.paperRight) {
    return `linear-gradient(135deg, ${palette.paper} 0%, ${palette.paperFoot} 55%, ${palette.paperRight} 100%)`;
  }
  if (palette.paperRight) {
    return `linear-gradient(135deg, ${palette.paper} 0%, ${palette.paperRight} 100%)`;
  }
  return palette.paper;
}

function toneColors(tone: ViewTone | undefined, isDark: boolean) {
  const table = isDark ? TONE_DARK : TONE_LIGHT;
  return table[tone ?? "neutral"] ?? table.neutral;
}

/* ---- CORS-safe external image loader (bounded LRU, never caches failures) -- */

const CORS_IMAGE_CACHE_MAX = 64;
const corsImageCache = new Map<string, HTMLImageElement>();
const inFlightCorsLoads = new Map<string, Promise<HTMLImageElement | null>>();

export function clearCorsImageCache(): void {
  corsImageCache.clear();
  inFlightCorsLoads.clear();
}

export function getCorsImageCacheSize(): number {
  return corsImageCache.size;
}

function getCachedCorsImage(url: string): HTMLImageElement | undefined {
  const hit = corsImageCache.get(url);
  if (!hit) return undefined;
  // Refresh LRU recency.
  corsImageCache.delete(url);
  corsImageCache.set(url, hit);
  return hit;
}

function setCachedCorsImage(url: string, img: HTMLImageElement): void {
  corsImageCache.delete(url);
  corsImageCache.set(url, img);
  while (corsImageCache.size > CORS_IMAGE_CACHE_MAX) {
    const oldest = corsImageCache.keys().next().value;
    if (oldest !== undefined) corsImageCache.delete(oldest);
    else break;
  }
}

/**
 * Loads an external HTTPS image with `crossOrigin = "anonymous"` so drawing it
 * onto a Canvas2D never taints the canvas. Any CORS failure, timeout or invalid
 * URL resolves to `null` without caching the failure so later retries succeed.
 */
export function loadSafeCorsImage(
  url: string,
  timeoutMs = 2500
): Promise<HTMLImageElement | null> {
  if (!isSafeHttpsUrl(url)) return Promise.resolve(null);
  const cached = getCachedCorsImage(url);
  if (cached) return Promise.resolve(cached);
  const pending = inFlightCorsLoads.get(url);
  if (pending) return pending;
  if (typeof Image === "undefined") return Promise.resolve(null);

  const promise = new Promise<HTMLImageElement | null>((resolve) => {
    const img = new Image();
    img.crossOrigin = "anonymous";
    let settled = false;
    const finish = (result: HTMLImageElement | null) => {
      if (settled) return;
      settled = true;
      cancelTimeout();
      inFlightCorsLoads.delete(url);
      if (result) setCachedCorsImage(url, result);
      resolve(result);
    };
    const cancelTimeout = uiClock.after(timeoutMs, () => finish(null));
    img.addEventListener(
      "load",
      () => {
        if (img.naturalWidth > 0 && img.naturalHeight > 0) finish(img);
        else finish(null);
      },
      { once: true }
    );
    img.addEventListener("error", () => finish(null), { once: true });
    try {
      img.src = url;
    } catch {
      finish(null);
    }
  });
  inFlightCorsLoads.set(url, promise);
  return promise;
}

function collectNodeIconUrls(
  node: ViewNode,
  state: ViewState,
  size: ViewSize,
  urls: Set<string>
): void {
  if (!evaluateWhen(node.when, state, size)) return;
  if (node.type === "surface") {
    if (typeof node.icon === "string" && isSafeHttpsUrl(node.icon)) {
      urls.add(node.icon);
    }
    for (const child of node.children) collectNodeIconUrls(child, state, size, urls);
    return;
  }
  if (node.type === "list") {
    for (const item of node.items) {
      if (!evaluateWhen(item.when, state, size)) continue;
      if (typeof item.icon === "string" && isSafeHttpsUrl(item.icon)) {
        urls.add(item.icon);
      }
    }
    return;
  }
  if (
    node.type === "stack" ||
    node.type === "row" ||
    node.type === "grid" ||
    node.type === "inset"
  ) {
    for (const child of node.children) collectNodeIconUrls(child, state, size, urls);
    return;
  }
  if (node.type === "tabs") {
    const boundRaw = node.bind ? readState(state, node.bind) : undefined;
    const activeId = typeof boundRaw === "string" ? boundRaw : node.active;
    const active = node.items.find((it) => it.id === activeId) ?? node.items[0];
    if (active) {
      for (const child of active.body) collectNodeIconUrls(child, state, size, urls);
    }
    return;
  }
  if (node.type === "collapse" && node.open) {
    for (const child of node.body) collectNodeIconUrls(child, state, size, urls);
  }
}

export function collectPosterImageUrls(poster: WidgetPosterPayload): string[] {
  const urls = new Set<string>();
  const iconUrl = poster.declarative?.iconUrl;
  if (iconUrl && isSafeHttpsUrl(iconUrl)) urls.add(iconUrl);
  const rawPayload = poster.declarative?.payload;
  if (rawPayload && isDeclarativeViewPayload(rawPayload)) {
    const mergedState: ViewState = {
      ...rawPayload.state,
      ...(poster.declarative?.answers
        ? sanitizeState(poster.declarative.answers)
        : undefined),
    };
    collectNodeIconUrls(rawPayload.view, mergedState, poster.size, urls);
  }
  for (const m of poster.meetings?.items ?? []) {
    for (const av of m.attendeeAvatars ?? []) {
      if (av && isSafeHttpsUrl(av)) urls.add(av);
    }
  }
  return [...urls];
}

/* ---- Single-slot PNG Blob Cache (0ms repeated Copy/Save) ------------------ */

let cachedBlobKey = "";
let cachedBlobValue: Blob | null = null;

export function getCachedWidgetPosterBlob(key: string): Blob | null {
  return key && key === cachedBlobKey ? cachedBlobValue : null;
}

export function setCachedWidgetPosterBlob(key: string, blob: Blob): void {
  cachedBlobKey = key;
  cachedBlobValue = blob;
}

export function clearWidgetPosterBlobCache(): void {
  cachedBlobKey = "";
  cachedBlobValue = null;
}

export function widgetPosterCacheKey(
  poster: WidgetPosterPayload,
  dateLabel: string,
  scale: number,
  fontFamily: string,
  loadedImageUrls?: readonly string[]
): string {
  return JSON.stringify([
    poster.id,
    poster.kind,
    poster.size,
    poster.title,
    poster.spaceName ?? "",
    poster.theme ?? null,
    poster.systemAppearance ?? "light",
    poster.declarative ?? null,
    poster.meetings ?? null,
    poster.collabs ?? null,
    poster.loop ?? null,
    dateLabel,
    scale,
    fontFamily,
    loadedImageUrls ? loadedImageUrls.toSorted() : [],
  ]);
}

/* ---- Drawing helpers ------------------------------------------------------ */

interface DrawEnv {
  readonly ctx: CanvasRenderingContext2D;
  readonly palette: PosterPalette;
  readonly sans: string;
  readonly mono: string;
  readonly size: WidgetPosterSize;
  readonly dryRun: boolean;
  readonly loadedImages?: ReadonlyMap<string, HTMLImageElement> | undefined;
}

function truncateLine(
  ctx: CanvasRenderingContext2D,
  text: string,
  maxWidth: number
): string {
  const cleaned = text.replace(/\s+/g, " ").trim();
  if (!cleaned) return "";
  if (ctx.measureText(cleaned).width <= maxWidth) return cleaned;
  const chars = Array.from(cleaned);
  let lo = 0;
  let hi = chars.length;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    const candidate = `${chars.slice(0, mid).join("").trimEnd()}…`;
    if (ctx.measureText(candidate).width <= maxWidth) lo = mid;
    else hi = mid - 1;
  }
  return lo > 0 ? `${chars.slice(0, lo).join("").trimEnd()}…` : "…";
}

function drawPillBadge(
  env: DrawEnv,
  label: string,
  x: number,
  y: number,
  tone: ViewTone | undefined,
  alignRight = false,
  maxWidth = 140
): number {
  const { ctx, palette, sans, dryRun } = env;
  ctx.font = `500 10.5px ${sans}`;
  const padX = 7;
  const height = 18;
  const text = truncateLine(ctx, label, Math.max(24, maxWidth - padX * 2));
  const textW = ctx.measureText(text).width;
  const width = Math.min(maxWidth, Math.ceil(textW + padX * 2));
  const rx = alignRight ? x - width : x;
  if (!dryRun) {
    const colors = toneColors(tone, palette.isDark);
    shareRoundedRectPath(ctx, rx, y, width, height, height / 2);
    ctx.fillStyle = colors.bg;
    // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
    ctx.fill();
    ctx.fillStyle = colors.fg;
    ctx.textBaseline = "middle";
    ctx.fillText(text, rx + padX, y + height / 2 + 0.5);
  }
  return width;
}

function drawAvatarStack(
  env: DrawEnv,
  names: readonly string[],
  x: number,
  y: number,
  diameter: number,
  maxCount = 3,
  avatars?: readonly (string | undefined)[]
): number {
  const { ctx, palette, sans, dryRun, loadedImages } = env;
  if (names.length === 0) return 0;
  const shown = names.slice(0, maxCount);
  const overlap = Math.round(diameter * 0.28);
  const step = diameter - overlap;
  const totalW = diameter + (shown.length - 1) * step;
  if (dryRun) return totalW;

  for (let i = 0; i < shown.length; i += 1) {
    const cx = x + i * step + diameter / 2;
    const cy = y + diameter / 2;
    const r = diameter / 2;
    const name = shown[i]!;
    const avatarUrl = avatars?.[i];
    const img = avatarUrl ? loadedImages?.get(avatarUrl) : undefined;

    ctx.save();
    ctx.beginPath();
    ctx.arc(cx, cy, r, 0, Math.PI * 2);
    ctx.closePath();
    if (img) {
      ctx.clip();
      try {
        ctx.drawImage(img, cx - r, cy - r, diameter, diameter);
      } catch {
        ctx.fillStyle = avatarSwatch(name);
        ctx.fillRect(cx - r, cy - r, diameter, diameter);
      }
    } else {
      ctx.fillStyle = avatarSwatch(name);
      // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
      ctx.fill();
      ctx.fillStyle = "#FFFFFF";
      ctx.font = `600 ${Math.round(diameter * 0.44)}px ${sans}`;
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      ctx.fillText(initialsOf(name), cx, cy + 0.5);
    }
    ctx.restore();

    ctx.save();
    ctx.beginPath();
    ctx.arc(cx, cy, r, 0, Math.PI * 2);
    ctx.strokeStyle = palette.card;
    ctx.lineWidth = 1.5;
    ctx.stroke();
    ctx.restore();
  }
  return totalW;
}

function drawCardHeader(
  env: DrawEnv,
  title: string,
  x: number,
  y: number,
  width: number,
  options?: {
    badge?: string | undefined;
    badgeTone?: ViewTone | undefined;
    count?: number | undefined;
    dotColor?: string | undefined;
    iconUrl?: string | undefined;
  }
): number {
  const { ctx, palette, sans, dryRun, loadedImages } = env;
  const rowH = 20;
  let leftX = x;
  let rightX = x + width;

  if (options?.iconUrl || options?.dotColor) {
    const img = options.iconUrl ? loadedImages?.get(options.iconUrl) : undefined;
    if (!dryRun) {
      if (img) {
        ctx.save();
        shareRoundedRectPath(ctx, leftX, y + 2, 16, 16, 4);
        ctx.clip();
        try {
          ctx.drawImage(img, leftX, y + 2, 16, 16);
        } catch {
          ctx.fillStyle = palette.accent;
          ctx.fillRect(leftX, y + 2, 16, 16);
        }
        ctx.restore();
      } else {
        ctx.save();
        ctx.beginPath();
        ctx.arc(leftX + 5, y + rowH / 2, 3.5, 0, Math.PI * 2);
        ctx.fillStyle = options.dotColor ?? palette.accent;
        // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
        ctx.fill();
        ctx.restore();
      }
    }
    leftX += img ? 22 : 16;
  }

  if (options?.badge) {
    const bw = drawPillBadge(
      env,
      options.badge,
      rightX,
      y + 1,
      options.badgeTone,
      true,
      110
    );
    rightX -= bw + 8;
  } else if (options?.count !== undefined && options.count > 0) {
    ctx.font = `500 11.5px ${sans}`;
    const countStr = String(options.count);
    const cw = ctx.measureText(countStr).width;
    if (!dryRun) {
      ctx.fillStyle = palette.meta;
      ctx.textBaseline = "middle";
      ctx.fillText(countStr, rightX - cw, y + rowH / 2);
    }
    rightX -= cw + 8;
  }

  ctx.font = `500 13px ${sans}`;
  const label = truncateLine(ctx, title, Math.max(40, rightX - leftX));
  if (!dryRun) {
    ctx.fillStyle = palette.ink;
    ctx.textBaseline = "middle";
    ctx.fillText(label, leftX, y + rowH / 2);
  }
  return rowH;
}

/* ---- Declarative UI Node Renderer ----------------------------------------- */

const GAP_PX: Record<string, number> = {
  xs: 4,
  sm: 8,
  md: 11,
  lg: 15,
};

function drawDeclarativeNode(
  env: DrawEnv,
  node: ViewNode,
  state: ViewState,
  x: number,
  y: number,
  width: number,
  maxBottom: number,
  iconUrl?: string
): number {
  const viewSize: ViewSize = env.size;
  if (!evaluateWhen(node.when, state, viewSize)) return 0;
  if (y >= maxBottom - 4) return 0;

  const { ctx, palette, sans, mono, dryRun } = env;
  const textOf = (tpl: string) => interpolateTemplate(tpl, state);

  switch (node.type) {
    case "surface": {
      let curY = y;
      if (node.title) {
        const badge = node.badge ? textOf(node.badge) : undefined;
        const resolvedIconUrl =
          iconUrl ??
          (typeof node.icon === "string" && isSafeHttpsUrl(node.icon)
            ? node.icon
            : undefined);
        curY += drawCardHeader(env, textOf(node.title), x, curY, width, {
          badge,
          badgeTone: partTone(node),
          dotColor: palette.accent,
          iconUrl: resolvedIconUrl,
        });
        if (node.subtitle) {
          ctx.font = `400 11.5px ${sans}`;
          const sub = truncateLine(ctx, textOf(node.subtitle), width);
          if (!dryRun) {
            ctx.fillStyle = palette.meta;
            ctx.textBaseline = "alphabetic";
            ctx.fillText(sub, x, curY + 13);
          }
          curY += 16;
        }
        curY += 10;
      }
      const gap = GAP_PX[node.density === "compact" ? "sm" : "md"] ?? 10;
      for (let i = 0; i < node.children.length; i += 1) {
        if (curY >= maxBottom - 4) break;
        const h = drawDeclarativeNode(
          env,
          node.children[i]!,
          state,
          x,
          curY,
          width,
          maxBottom
        );
        if (h > 0) curY += h + gap;
      }
      if (curY > y) curY -= gap;
      return Math.max(0, curY - y);
    }

    case "stack": {
      const gap = GAP_PX[node.gap ?? "md"] ?? 10;
      let curY = y;
      let drawn = 0;
      for (const child of node.children) {
        if (curY >= maxBottom - 4) break;
        const h = drawDeclarativeNode(env, child, state, x, curY, width, maxBottom);
        if (h > 0) {
          curY += h + gap;
          drawn += 1;
        }
      }
      return drawn > 0 ? curY - gap - y : 0;
    }

    case "row": {
      const visible = node.children.filter((c) =>
        evaluateWhen(c.when, state, viewSize)
      );
      if (visible.length === 0) return 0;
      const gap = GAP_PX[node.gap ?? "md"] ?? 10;
      const colW = (width - gap * (visible.length - 1)) / visible.length;
      let maxH = 0;
      for (let i = 0; i < visible.length; i += 1) {
        const cx = x + i * (colW + gap);
        const h = drawDeclarativeNode(env, visible[i]!, state, cx, y, colW, maxBottom);
        if (h > maxH) maxH = h;
      }
      return maxH;
    }

    case "grid": {
      const visible = node.children.filter((c) =>
        evaluateWhen(c.when, state, viewSize)
      );
      if (visible.length === 0) return 0;
      const cols = Math.max(
        1,
        Math.min(
          4,
          typeof node.cols === "number" ? node.cols : env.size === "small" ? 2 : 3
        )
      );
      const gap = GAP_PX[node.gap ?? "md"] ?? 10;
      const colW = (width - gap * (cols - 1)) / cols;
      let curY = y;
      for (let i = 0; i < visible.length; i += cols) {
        if (curY >= maxBottom - 4) break;
        let rowH = 0;
        for (let c = 0; c < cols && i + c < visible.length; c += 1) {
          const cx = x + c * (colW + gap);
          const h = drawDeclarativeNode(
            env,
            visible[i + c]!,
            state,
            cx,
            curY,
            colW,
            maxBottom
          );
          if (h > rowH) rowH = h;
        }
        curY += rowH + gap;
      }
      return Math.max(0, curY - gap - y);
    }

    case "inset": {
      const pad = 11;
      const innerW = Math.max(20, width - pad * 2);
      // Measure first so we can draw the well behind the children.
      const measureEnv: DrawEnv = { ...env, dryRun: true };
      let innerH = 0;
      const gap = 8;
      for (const child of node.children) {
        const h = drawDeclarativeNode(
          measureEnv,
          child,
          state,
          x + pad,
          y + pad + innerH,
          innerW,
          maxBottom - pad
        );
        if (h > 0) innerH += h + gap;
      }
      if (innerH > 0) innerH -= gap;
      const totalH = Math.min(maxBottom - y, innerH + pad * 2);
      if (totalH <= pad) return 0;
      if (!dryRun) {
        shareRoundedRectPath(ctx, x, y, width, totalH, 12);
        ctx.fillStyle = palette.well;
        // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
        ctx.fill();
        let curY = y + pad;
        for (const child of node.children) {
          if (curY >= y + totalH - pad) break;
          const h = drawDeclarativeNode(
            env,
            child,
            state,
            x + pad,
            curY,
            innerW,
            y + totalH - pad
          );
          if (h > 0) curY += h + gap;
        }
      }
      return totalH;
    }

    case "divider": {
      if (!dryRun) {
        ctx.save();
        ctx.beginPath();
        ctx.moveTo(x, y + 0.5);
        ctx.lineTo(x + width, y + 0.5);
        ctx.strokeStyle = palette.rule;
        ctx.lineWidth = 0.5;
        ctx.stroke();
        ctx.restore();
      }
      return 1;
    }

    case "text": {
      const words = textOf(node.text);
      if (!words) return 0;
      const fontSize =
        node.role === "title"
          ? 16
          : node.role === "heading"
            ? 14
            : node.role === "caption" || node.role === "label" || node.role === "mono"
              ? 11.5
              : 13;
      const lineH = Math.round(fontSize * 1.42);
      const weight =
        node.bold || node.role === "title" || node.role === "heading"
          ? 600
          : node.role === "label"
            ? 500
            : 400;
      const family = node.role === "mono" ? mono : sans;
      ctx.font = `${weight} ${fontSize}px ${family}`;
      const maxLines = Math.max(
        1,
        Math.min(
          typeof node.lines === "number" ? node.lines : 4,
          Math.floor((maxBottom - y) / lineH)
        )
      );
      if (maxLines <= 0) return 0;
      const lines = wrapSharePlainText(ctx, words, width, maxLines);
      if (!dryRun) {
        const color =
          node.tone && node.tone !== "neutral"
            ? toneColors(node.tone, palette.isDark).fg
            : node.muted || node.role === "caption" || node.role === "label"
              ? palette.meta
              : node.role === "title" || node.role === "heading" || node.bold
                ? palette.ink
                : palette.inkSecondary;
        ctx.fillStyle = color;
        ctx.textBaseline = "alphabetic";
        for (let i = 0; i < lines.length; i += 1) {
          ctx.fillText(lines[i]!, x, y + i * lineH + fontSize);
        }
      }
      return lines.length * lineH;
    }

    case "metric": {
      const rawVal = typeof node.value === "number" ? node.value : textOf(node.value);
      const { value, unit } = figureWords(rawVal, node.unit ? textOf(node.unit) : "");
      let curY = y;
      if (node.label) {
        ctx.font = `500 11.5px ${sans}`;
        const lbl = truncateLine(ctx, textOf(node.label), width);
        if (!dryRun) {
          ctx.fillStyle = palette.meta;
          ctx.textBaseline = "alphabetic";
          ctx.fillText(lbl, x, curY + 11);
        }
        curY += 16;
      }

      // Scale figure size down cleanly if value is wide for its column.
      let figSize = width >= 200 ? 30 : width >= 130 ? 24 : 20;
      ctx.font = `600 ${figSize}px ${sans}`;
      while (figSize > 16 && ctx.measureText(value).width > width - (unit ? 24 : 0)) {
        figSize -= 2;
        ctx.font = `600 ${figSize}px ${sans}`;
      }
      const valW = ctx.measureText(value).width;
      const baseline = curY + figSize;
      if (!dryRun) {
        ctx.fillStyle = palette.ink;
        ctx.textBaseline = "alphabetic";
        ctx.fillText(value, x, baseline);
        if (unit) {
          ctx.font = `500 12px ${sans}`;
          ctx.fillStyle = palette.meta;
          ctx.fillText(
            truncateLine(ctx, unit, Math.max(16, width - valW - 4)),
            x + valW + 4,
            baseline
          );
        }
      }
      curY += figSize + 5;

      if (node.delta) {
        const arrow =
          node.delta.direction === "up"
            ? "↑ "
            : node.delta.direction === "down"
              ? "↓ "
              : "";
        const good = node.delta.good ?? node.delta.direction !== "down";
        const tone: ViewTone =
          node.delta.direction === "flat" ? "neutral" : good ? "success" : "error";
        drawPillBadge(
          env,
          `${arrow}${textOf(node.delta.value)}`,
          x,
          curY,
          tone,
          false,
          width
        );
        curY += 20;
      }
      return curY - y;
    }

    case "badge": {
      drawPillBadge(env, textOf(node.label), x, y, partTone(node), false, width);
      return 20;
    }

    case "progress": {
      const val = resolveNumericValue(node.value ?? 0, state);
      const max = node.max ?? 100;
      const pct = max > 0 ? Math.max(0, Math.min(1, val / max)) : 0;
      let curY = y;
      if (node.label) {
        ctx.font = `500 12px ${sans}`;
        const pctStr = `${Math.round(pct * 100)}%`;
        const pctW = ctx.measureText(pctStr).width;
        if (!dryRun) {
          ctx.fillStyle = palette.inkSecondary;
          ctx.textBaseline = "alphabetic";
          ctx.fillText(
            truncateLine(ctx, textOf(node.label), width - pctW - 8),
            x,
            curY + 12
          );
          ctx.fillStyle = palette.ink;
          ctx.fillText(pctStr, x + width - pctW, curY + 12);
        }
        curY += 18;
      }
      const trackH = 6;
      if (!dryRun) {
        shareRoundedRectPath(ctx, x, curY, width, trackH, trackH / 2);
        ctx.fillStyle = palette.well;
        // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
        ctx.fill();
        if (pct > 0) {
          const fillW = Math.max(trackH, width * pct);
          shareRoundedRectPath(ctx, x, curY, fillW, trackH, trackH / 2);
          ctx.fillStyle =
            node.tone && node.tone !== "neutral"
              ? toneColors(node.tone, palette.isDark).fg
              : palette.accent;
          // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
          ctx.fill();
        }
      }
      return curY + trackH - y + 2;
    }

    case "gauge": {
      const val = resolveNumericValue(node.value, state);
      const max = node.max ?? 100;
      const pct = max > 0 ? Math.max(0, Math.min(1, val / max)) : 0;
      const radius = Math.min(48, Math.max(28, width * 0.28));
      const height = radius + 24;
      if (y + height > maxBottom) return 0;
      if (!dryRun) {
        const cx = x + width / 2;
        const cy = y + radius + 6;
        ctx.save();
        ctx.lineCap = "round";
        ctx.lineWidth = 7;
        ctx.beginPath();
        ctx.arc(cx, cy, radius, Math.PI, 0, false);
        ctx.strokeStyle = palette.well;
        ctx.stroke();
        if (pct > 0) {
          ctx.beginPath();
          ctx.arc(cx, cy, radius, Math.PI, Math.PI + Math.PI * pct, false);
          ctx.strokeStyle =
            node.tone && node.tone !== "neutral"
              ? toneColors(node.tone, palette.isDark).fg
              : palette.accent;
          ctx.stroke();
        }
        ctx.fillStyle = palette.ink;
        ctx.font = `600 18px ${sans}`;
        ctx.textAlign = "center";
        ctx.textBaseline = "alphabetic";
        ctx.fillText(
          node.valueText ? textOf(node.valueText) : formatFiniteNumber(val),
          cx,
          cy - 4
        );
        if (node.label) {
          ctx.fillStyle = palette.meta;
          ctx.font = `500 11px ${sans}`;
          ctx.fillText(truncateLine(ctx, textOf(node.label), width), cx, cy + 14);
        }
        ctx.restore();
      }
      return height;
    }

    case "kv": {
      const rowH = 24;
      let curY = y;
      for (let i = 0; i < node.items.length; i += 1) {
        if (curY + rowH > maxBottom) break;
        const item = node.items[i]!;
        if (!dryRun) {
          if (i > 0) {
            ctx.beginPath();
            ctx.moveTo(x, curY);
            ctx.lineTo(x + width, curY);
            ctx.strokeStyle = palette.rule;
            ctx.lineWidth = 0.5;
            ctx.stroke();
          }
          const valStr =
            typeof item.value === "number"
              ? formatFiniteNumber(item.value)
              : textOf(item.value);
          ctx.font = item.mono ? `500 11.5px ${mono}` : `500 12.5px ${sans}`;
          const valText = truncateLine(ctx, valStr, width * 0.58);
          const valW = ctx.measureText(valText).width;
          ctx.fillStyle =
            item.tone && item.tone !== "neutral"
              ? toneColors(item.tone, palette.isDark).fg
              : palette.ink;
          ctx.textBaseline = "middle";
          ctx.fillText(valText, x + width - valW, curY + rowH / 2);

          ctx.font = `400 12px ${sans}`;
          ctx.fillStyle = palette.meta;
          ctx.fillText(
            truncateLine(ctx, textOf(item.label), Math.max(24, width - valW - 10)),
            x,
            curY + rowH / 2
          );
        }
        curY += rowH;
      }
      return curY - y;
    }

    case "list": {
      const items = node.items.filter((item) =>
        evaluateWhen(item.when, state, viewSize)
      );
      let curY = y;
      for (let i = 0; i < items.length; i += 1) {
        const item = items[i]!;
        const hasSub = Boolean(item.subtitle);
        const rowH = hasSub ? 34 : 24;
        if (curY + rowH > maxBottom) break;
        if (!dryRun) {
          if (i > 0) {
            ctx.beginPath();
            ctx.moveTo(x, curY);
            ctx.lineTo(x + width, curY);
            ctx.strokeStyle = palette.rule;
            ctx.lineWidth = 0.5;
            ctx.stroke();
          }
          let leftX = x;
          let rightX = x + width;
          const tone = partTone(item);

          if (node.marker === "number") {
            ctx.fillStyle = palette.well;
            ctx.beginPath();
            ctx.arc(leftX + 8, curY + rowH / 2, 8, 0, Math.PI * 2);
            // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
            ctx.fill();
            ctx.fillStyle = palette.inkSecondary;
            ctx.font = `500 10px ${sans}`;
            ctx.textAlign = "center";
            ctx.textBaseline = "middle";
            ctx.fillText(String(i + 1), leftX + 8, curY + rowH / 2 + 0.5);
            ctx.textAlign = "left";
            leftX += 22;
          } else if (node.marker === "bar") {
            shareRoundedRectPath(ctx, leftX, curY + 5, 3, rowH - 10, 1.5);
            ctx.fillStyle =
              tone && tone !== "neutral"
                ? toneColors(tone, palette.isDark).fg
                : palette.meta;
            // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
            ctx.fill();
            leftX += 10;
          } else if (
            typeof item.icon === "string" &&
            isSafeHttpsUrl(item.icon) &&
            env.loadedImages?.get(item.icon)
          ) {
            const img = env.loadedImages.get(item.icon)!;
            const iconY = curY + (hasSub ? 4 : (rowH - 16) / 2);
            ctx.save();
            shareRoundedRectPath(ctx, leftX, iconY, 16, 16, 4);
            ctx.clip();
            try {
              ctx.drawImage(img, leftX, iconY, 16, 16);
            } catch {
              ctx.fillStyle = palette.accent;
              ctx.fillRect(leftX, iconY, 16, 16);
            }
            ctx.restore();
            leftX += 22;
          } else if (item.status || (tone && tone !== "neutral")) {
            ctx.beginPath();
            ctx.arc(leftX + 4, curY + (hasSub ? 12 : rowH / 2), 3, 0, Math.PI * 2);
            ctx.fillStyle = toneColors(tone, palette.isDark).fg;
            // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
            ctx.fill();
            leftX += 13;
          }

          if (item.lead) {
            ctx.font = `500 11px ${mono}`;
            const leadText = truncateLine(ctx, textOf(item.lead), 52);
            const lw = ctx.measureText(leadText).width;
            ctx.fillStyle = palette.meta;
            ctx.textBaseline = "middle";
            ctx.fillText(leadText, leftX, curY + (hasSub ? 12 : rowH / 2));
            leftX += lw + 8;
          }

          if (item.badge) {
            const bw = drawPillBadge(
              env,
              textOf(item.badge),
              rightX,
              curY + (rowH - 18) / 2,
              tone,
              true,
              96
            );
            rightX -= bw + 8;
          } else if (item.meta) {
            ctx.font = `400 11.5px ${sans}`;
            const metaText = truncateLine(ctx, textOf(item.meta), 80);
            const mw = ctx.measureText(metaText).width;
            ctx.fillStyle = palette.meta;
            ctx.textBaseline = "middle";
            ctx.fillText(metaText, rightX - mw, curY + (hasSub ? 12 : rowH / 2));
            rightX -= mw + 8;
          }

          const availW = Math.max(30, rightX - leftX);
          ctx.font = `500 12.5px ${sans}`;
          ctx.fillStyle = palette.ink;
          ctx.textBaseline = "middle";
          ctx.fillText(
            truncateLine(ctx, textOf(item.title), availW),
            leftX,
            curY + (hasSub ? 12 : rowH / 2)
          );
          if (hasSub && item.subtitle) {
            ctx.font = `400 11px ${sans}`;
            ctx.fillStyle = palette.meta;
            ctx.fillText(
              truncateLine(ctx, textOf(item.subtitle), availW),
              leftX,
              curY + 25
            );
          }
        }
        curY += rowH;
      }
      return curY - y;
    }

    case "chart": {
      const firstSeries = node.series?.[0];
      const values = firstSeries?.values ?? node.values ?? [];
      if (values.length === 0) return 0;
      const labels = node.labels ?? [];
      const chartH = Math.min(env.size === "small" ? 78 : 104, maxBottom - y - 16);
      if (chartH < 36) return 0;
      const totalH = chartH + (node.title ? 18 : 0) + 16;
      if (!dryRun) {
        let topY = y;
        if (node.title) {
          ctx.font = `500 11.5px ${sans}`;
          ctx.fillStyle = palette.meta;
          ctx.textBaseline = "alphabetic";
          ctx.fillText(truncateLine(ctx, textOf(node.title), width), x, topY + 11);
          topY += 18;
        }
        const [domainMin, domainMax] = chartDomain(values);
        const minVal = node.chart === "bar" ? Math.min(0, domainMin) : domainMin;
        const maxVal = node.max ?? domainMax;
        const span = maxVal - minVal || 1;
        const chartTone = firstSeries?.tone ?? node.tone;
        const strokeColor =
          chartTone && chartTone !== "neutral"
            ? toneColors(chartTone, palette.isDark).fg
            : palette.accent;

        if (node.chart === "bar") {
          const n = values.length;
          const gap = Math.max(3, Math.min(8, width / (n * 4)));
          const barW = Math.max(4, (width - gap * (n - 1)) / n);
          let maxIdx = 0;
          for (let i = 1; i < n; i += 1) {
            if (values[i]! > values[maxIdx]!) maxIdx = i;
          }
          for (let i = 0; i < n; i += 1) {
            const norm = Math.max(0.06, (values[i]! - minVal) / span);
            const bh = Math.max(4, norm * (chartH - 4));
            const bx = x + i * (barW + gap);
            const by = topY + chartH - bh;
            shareRoundedRectPath(ctx, bx, by, barW, bh, Math.min(4, barW / 2));
            ctx.fillStyle =
              i === n - 1 || i === maxIdx
                ? strokeColor
                : palette.isDark
                  ? "rgba(255, 255, 255, 0.22)"
                  : "rgba(26, 27, 30, 0.16)";
            // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
            ctx.fill();
          }
        } else {
          // Smooth line + soft vertical gradient area fill.
          const coords = values.map((val, idx) => ({
            px:
              values.length === 1
                ? x + width / 2
                : x + (idx / (values.length - 1)) * width,
            py: topY + chartH - 6 - ((val - minVal) / span) * (chartH - 12),
          }));

          ctx.save();
          // Area fill under the line (zero Path2D allocation).
          ctx.beginPath();
          ctx.moveTo(coords[0]!.px, coords[0]!.py);
          for (let i = 0; i < coords.length - 1; i += 1) {
            const curr = coords[i]!;
            const next = coords[i + 1]!;
            const midX = (curr.px + next.px) / 2;
            ctx.bezierCurveTo(midX, curr.py, midX, next.py, next.px, next.py);
          }
          ctx.lineTo(coords.at(-1)!.px, topY + chartH);
          ctx.lineTo(coords[0]!.px, topY + chartH);
          ctx.closePath();
          const grad = ctx.createLinearGradient(0, topY, 0, topY + chartH);
          grad.addColorStop(
            0,
            palette.isDark ? "rgba(240, 106, 66, 0.22)" : "rgba(217, 78, 40, 0.16)"
          );
          grad.addColorStop(1, "rgba(217, 78, 40, 0)");
          ctx.fillStyle = grad;
          // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
          ctx.fill();

          ctx.beginPath();
          ctx.moveTo(coords[0]!.px, coords[0]!.py);
          for (let i = 0; i < coords.length - 1; i += 1) {
            const curr = coords[i]!;
            const next = coords[i + 1]!;
            const midX = (curr.px + next.px) / 2;
            ctx.bezierCurveTo(midX, curr.py, midX, next.py, next.px, next.py);
          }
          ctx.strokeStyle = strokeColor;
          ctx.lineWidth = 2;
          ctx.lineJoin = "round";
          ctx.lineCap = "round";
          ctx.stroke();

          // Highlight latest point.
          const last = coords.at(-1)!;
          ctx.beginPath();
          ctx.arc(last.px, last.py, 3.5, 0, Math.PI * 2);
          ctx.fillStyle = strokeColor;
          // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
          ctx.fill();
          ctx.strokeStyle = palette.card;
          ctx.lineWidth = 1.5;
          ctx.stroke();
          ctx.restore();
        }

        // First and last x-axis labels.
        const firstLabel = labels[0] ? textOf(labels[0]) : "";
        const lastLabel = labels.length > 1 ? textOf(labels.at(-1)!) : "";
        ctx.font = `400 10px ${mono}`;
        ctx.fillStyle = palette.meta;
        ctx.textBaseline = "alphabetic";
        if (firstLabel) {
          ctx.fillText(
            truncateLine(ctx, firstLabel, width * 0.45),
            x,
            topY + chartH + 13
          );
        }
        if (lastLabel) {
          const text = truncateLine(ctx, lastLabel, width * 0.45);
          const tw = ctx.measureText(text).width;
          ctx.fillText(text, x + width - tw, topY + chartH + 13);
        }
      }
      return totalH;
    }

    case "table": {
      if (node.columns.length === 0) return 0;
      const colW = width / node.columns.length;
      const rowH = 22;
      let curY = y;
      if (curY + rowH > maxBottom) return 0;
      if (!dryRun) {
        ctx.font = `500 10.5px ${sans}`;
        ctx.fillStyle = palette.meta;
        ctx.textBaseline = "middle";
        for (let c = 0; c < node.columns.length; c += 1) {
          ctx.fillText(
            truncateLine(ctx, textOf(node.columns[c]!), colW - 6),
            x + c * colW,
            curY + rowH / 2
          );
        }
        ctx.beginPath();
        ctx.moveTo(x, curY + rowH);
        ctx.lineTo(x + width, curY + rowH);
        ctx.strokeStyle = palette.rule;
        ctx.lineWidth = 0.5;
        ctx.stroke();
      }
      curY += rowH;
      for (const row of node.rows) {
        if (curY + rowH > maxBottom) break;
        if (!dryRun) {
          ctx.font = `400 12px ${sans}`;
          ctx.textBaseline = "middle";
          for (let c = 0; c < node.columns.length; c += 1) {
            const cell = row[c];
            const text =
              cell === null || cell === undefined
                ? "—"
                : typeof cell === "object"
                  ? textOf(cell.text)
                  : typeof cell === "number"
                    ? formatFiniteNumber(cell)
                    : textOf(String(cell));
            ctx.fillStyle = c === 0 ? palette.ink : palette.inkSecondary;
            ctx.fillText(
              truncateLine(ctx, text, colW - 6),
              x + c * colW,
              curY + rowH / 2
            );
          }
        }
        curY += rowH;
      }
      return curY - y;
    }

    case "range_bar": {
      const span = node.max - node.min || 1;
      const h = node.label ? 24 : 10;
      if (!dryRun) {
        let barY = y;
        if (node.label) {
          ctx.font = `500 11.5px ${sans}`;
          ctx.fillStyle = palette.inkSecondary;
          ctx.textBaseline = "alphabetic";
          ctx.fillText(truncateLine(ctx, textOf(node.label), width), x, barY + 11);
          barY += 16;
        }
        shareRoundedRectPath(ctx, x, barY, width, 6, 3);
        ctx.fillStyle = palette.well;
        // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
        ctx.fill();
        for (const range of node.ranges) {
          const startPct = Math.max(0, Math.min(1, (range.start - node.min) / span));
          const endPct = Math.max(startPct, Math.min(1, (range.end - node.min) / span));
          const segX = x + startPct * width;
          const segW = Math.max(6, (endPct - startPct) * width);
          shareRoundedRectPath(ctx, segX, barY, segW, 6, 3);
          ctx.fillStyle =
            range.tone && range.tone !== "neutral"
              ? toneColors(range.tone, palette.isDark).fg
              : palette.accent;
          // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
          ctx.fill();
        }
      }
      return h;
    }

    case "diff": {
      const h = node.title ? 40 : 22;
      if (!dryRun) {
        let curY = y;
        if (node.title) {
          ctx.font = `500 11.5px ${sans}`;
          ctx.fillStyle = palette.meta;
          ctx.textBaseline = "alphabetic";
          ctx.fillText(truncateLine(ctx, textOf(node.title), width), x, curY + 12);
          curY += 18;
        }
        const summary = node.segments.map((seg) => textOf(seg.text)).join("");
        ctx.font = `400 12px ${sans}`;
        ctx.fillStyle = palette.inkSecondary;
        ctx.textBaseline = "middle";
        ctx.fillText(truncateLine(ctx, summary, width), x, curY + 10);
      }
      return h;
    }

    case "tabs": {
      const boundRaw = node.bind ? readState(state, node.bind) : undefined;
      const activeId = typeof boundRaw === "string" ? boundRaw : node.active;
      const active = node.items.find((it) => it.id === activeId) ?? node.items[0];
      if (!active) return 0;
      let curY = y;
      drawPillBadge(env, textOf(active.label), x, curY, "neutral", false, width);
      curY += 26;
      for (const child of active.body) {
        if (curY >= maxBottom - 4) break;
        const h = drawDeclarativeNode(env, child, state, x, curY, width, maxBottom);
        if (h > 0) curY += h + 10;
      }
      return Math.max(0, curY - y);
    }

    case "collapse": {
      const h = 22;
      if (!dryRun) {
        ctx.font = `500 12.5px ${sans}`;
        ctx.fillStyle = palette.ink;
        ctx.textBaseline = "middle";
        ctx.fillText(truncateLine(ctx, textOf(node.title), width), x, y + h / 2);
      }
      let curY = y + h;
      if (node.open) {
        curY += 6;
        for (const child of node.body) {
          if (curY >= maxBottom - 4) break;
          const ch = drawDeclarativeNode(env, child, state, x, curY, width, maxBottom);
          if (ch > 0) curY += ch + 8;
        }
      }
      return curY - y;
    }

    case "toggle":
    case "slider":
    case "stepper": {
      const raw = readState(state, node.bind);
      const valStr =
        node.type === "toggle"
          ? raw
            ? "On"
            : "Off"
          : `${formatFiniteNumber(typeof raw === "number" ? raw : Number(raw) || node.min)}${"unit" in node && node.unit ? ` ${node.unit}` : ""}`;
      const h = 22;
      if (!dryRun) {
        ctx.font = `400 12.5px ${sans}`;
        ctx.fillStyle = palette.inkSecondary;
        ctx.textBaseline = "middle";
        ctx.fillText(truncateLine(ctx, textOf(node.label), width * 0.65), x, y + h / 2);
        ctx.font = `500 12.5px ${sans}`;
        ctx.fillStyle = palette.ink;
        const vt = truncateLine(ctx, valStr, width * 0.32);
        const vw = ctx.measureText(vt).width;
        ctx.fillText(vt, x + width - vw, y + h / 2);
      }
      return h;
    }

    case "segmented": {
      const raw = readState(state, node.bind);
      const picked = node.options.find((o) => o.value === raw) ?? node.options[0];
      if (!picked) return 0;
      drawPillBadge(env, textOf(picked.label), x, y, "neutral", false, width);
      return 22;
    }

    case "svg": {
      const box = parseViewBox(node.viewBox);
      if (!box) return 0;
      const [, , vw, vh] = box;
      const drawH = Math.min(96, Math.max(32, (width * vh) / vw));
      if (y + drawH > maxBottom) return 0;
      if (!dryRun && typeof Path2D !== "undefined") {
        const scale = Math.min(width / vw, drawH / vh);
        ctx.save();
        ctx.translate(x + (width - vw * scale) / 2, y + (drawH - vh * scale) / 2);
        ctx.scale(scale, scale);
        for (const shape of node.shapes.slice(0, 64).filter(isSafeSvgShape)) {
          const color =
            shape.tone === "muted"
              ? palette.meta
              : shape.tone && shape.tone !== "neutral"
                ? toneColors(shape.tone, palette.isDark).fg
                : palette.inkSecondary;
          ctx.fillStyle = shape.fill ? color : "transparent";
          ctx.strokeStyle = shape.fill ? "transparent" : color;
          ctx.lineWidth = shape.strokeWidth ?? 1.5;
          if (shape.type === "path") {
            const p = new Path2D(shape.d);
            // oxlint-disable-next-line unicorn/no-array-fill-with-reference-type -- CanvasRenderingContext2D.fill(Path2D), not Array.prototype.fill
            if (shape.fill) ctx.fill(p);
            else ctx.stroke(p);
          } else if (shape.type === "circle") {
            ctx.beginPath();
            ctx.arc(shape.cx, shape.cy, shape.r, 0, Math.PI * 2);
            // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
            if (shape.fill) ctx.fill();
            else ctx.stroke();
          } else if (shape.type === "rect") {
            shareRoundedRectPath(
              ctx,
              shape.x,
              shape.y,
              shape.width,
              shape.height,
              shape.rx ?? 0
            );
            // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
            if (shape.fill) ctx.fill();
            else ctx.stroke();
          } else if (shape.type === "line") {
            ctx.beginPath();
            ctx.moveTo(shape.x1, shape.y1);
            ctx.lineTo(shape.x2, shape.y2);
            ctx.stroke();
          }
        }
        ctx.restore();
      }
      return drawH;
    }

    case "button":
    case "link":
      // Pure interactive controls are omitted from static poster exports.
      return 0;

    default:
      return 0;
  }
}

/* ---- Builtin Widget Renderers --------------------------------------------- */

function drawMeetingsWidget(
  env: DrawEnv,
  poster: WidgetPosterPayload,
  x: number,
  y: number,
  width: number,
  maxBottom: number
): number {
  const { ctx, palette, sans, mono, dryRun } = env;
  const items = poster.meetings?.items ?? [];
  const emptyText = poster.meetings?.emptyText ?? "No meetings today";
  let curY = y;

  if (poster.size === "small" && items.length > 0) {
    const first = items[0]!;
    curY += drawCardHeader(env, poster.title, x, curY, width, {
      dotColor: palette.accent,
      count: items.length,
    });
    curY += 16;

    if (first.timeLabel) {
      ctx.font = `600 30px ${sans}`;
      if (!dryRun) {
        ctx.fillStyle = palette.ink;
        ctx.textBaseline = "alphabetic";
        ctx.fillText(first.timeLabel, x, curY + 28);
      }
      curY += 36;
    }

    ctx.font = `500 14px ${sans}`;
    const titleLines = wrapSharePlainText(ctx, first.title, width, 2);
    if (!dryRun) {
      ctx.fillStyle = palette.ink;
      ctx.textBaseline = "alphabetic";
      for (let i = 0; i < titleLines.length; i += 1) {
        ctx.fillText(titleLines[i]!, x, curY + i * 20 + 14);
      }
    }
    curY += titleLines.length * 20 + 10;

    if (first.meta) {
      drawPillBadge(env, first.meta, x, curY, "info", false, width);
      curY += 24;
    }

    if (
      first.attendeeNames &&
      first.attendeeNames.length > 0 &&
      curY + 24 <= maxBottom
    ) {
      drawAvatarStack(env, first.attendeeNames, x, curY, 22, 4, first.attendeeAvatars);
      curY += 24;
    }
    return curY - y;
  }

  curY += drawCardHeader(env, poster.title, x, curY, width, {
    dotColor: palette.accent,
    count: items.length,
  });
  curY += 12;

  if (items.length === 0) {
    ctx.font = `400 13px ${sans}`;
    if (!dryRun) {
      ctx.fillStyle = palette.meta;
      ctx.textBaseline = "alphabetic";
      ctx.fillText(truncateLine(ctx, emptyText, width), x, curY + 14);
    }
    return curY + 24 - y;
  }

  const rowH = 34;
  for (let i = 0; i < items.length; i += 1) {
    if (curY + rowH > maxBottom) break;
    const item = items[i]!;
    if (!dryRun) {
      if (i > 0) {
        ctx.beginPath();
        ctx.moveTo(x, curY);
        ctx.lineTo(x + width, curY);
        ctx.strokeStyle = palette.rule;
        ctx.lineWidth = 0.5;
        ctx.stroke();
      }
      let leftX = x;
      let rightX = x + width;
      if (item.timeLabel) {
        ctx.font = `500 11.5px ${mono}`;
        ctx.fillStyle = palette.meta;
        ctx.textBaseline = "middle";
        ctx.fillText(item.timeLabel, leftX, curY + rowH / 2);
        leftX += 48;
      }
      shareRoundedRectPath(ctx, leftX, curY + 7, 3, rowH - 14, 1.5);
      ctx.fillStyle = i === 0 ? palette.accent : palette.meta;
      // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
      ctx.fill();
      leftX += 11;

      if (item.meta) {
        ctx.font = `400 11px ${sans}`;
        const mt = truncateLine(ctx, item.meta, 84);
        const mw = ctx.measureText(mt).width;
        ctx.fillStyle = palette.meta;
        ctx.textBaseline = "middle";
        ctx.fillText(mt, rightX - mw, curY + rowH / 2);
        rightX -= mw + 10;
      }

      ctx.font = `500 13px ${sans}`;
      ctx.fillStyle = palette.ink;
      ctx.textBaseline = "middle";
      ctx.fillText(
        truncateLine(ctx, item.title, Math.max(40, rightX - leftX)),
        leftX,
        curY + rowH / 2
      );
    }
    curY += rowH;
  }
  return curY - y;
}

function drawCollabsWidget(
  env: DrawEnv,
  poster: WidgetPosterPayload,
  x: number,
  y: number,
  width: number,
  maxBottom: number
): number {
  const { ctx, palette, sans, dryRun } = env;
  const items = poster.collabs?.items ?? [];
  const emptyText = poster.collabs?.emptyText ?? "No active collaborations";
  let curY = y;

  curY += drawCardHeader(env, poster.title, x, curY, width, {
    dotColor: toneColors("success", palette.isDark).fg,
    count: poster.size === "large" ? items.length : undefined,
  });
  curY += 12;

  if (items.length === 0) {
    ctx.font = `400 13px ${sans}`;
    if (!dryRun) {
      ctx.fillStyle = palette.meta;
      ctx.textBaseline = "alphabetic";
      ctx.fillText(truncateLine(ctx, emptyText, width), x, curY + 14);
    }
    return curY + 24 - y;
  }

  if (poster.size === "small") {
    const allNames = items.flatMap((it) => it.names ?? []);
    const uniqueNames = [...new Set(allNames)];
    curY += 16;
    ctx.font = `600 32px ${sans}`;
    if (!dryRun) {
      ctx.fillStyle = palette.ink;
      ctx.textBaseline = "alphabetic";
      ctx.fillText(String(items.length), x, curY + 30);
    }
    if (uniqueNames.length > 0) {
      const stackW = drawAvatarStack(
        { ...env, dryRun: true },
        uniqueNames,
        0,
        0,
        24,
        3
      );
      drawAvatarStack(env, uniqueNames, x + width - stackW, curY + 6, 24, 3);
    }
    curY += 42;
    ctx.font = `400 12.5px ${sans}`;
    const lines = wrapSharePlainText(ctx, items[0]!.title, width, 2);
    if (!dryRun) {
      ctx.fillStyle = palette.inkSecondary;
      ctx.textBaseline = "alphabetic";
      for (let i = 0; i < lines.length; i += 1) {
        ctx.fillText(lines[i]!, x, curY + i * 18 + 12);
      }
    }
    return curY + lines.length * 18 - y;
  }

  const rowH = 34;
  for (let i = 0; i < items.length; i += 1) {
    if (curY + rowH > maxBottom) break;
    const item = items[i]!;
    if (!dryRun) {
      if (i > 0) {
        ctx.beginPath();
        ctx.moveTo(x, curY);
        ctx.lineTo(x + width, curY);
        ctx.strokeStyle = palette.rule;
        ctx.lineWidth = 0.5;
        ctx.stroke();
      }
      const dotTone: ViewTone =
        item.status === "needs_review"
          ? "warning"
          : item.status === "invited"
            ? "info"
            : "success";
      ctx.beginPath();
      ctx.arc(x + 5, curY + rowH / 2, 3.5, 0, Math.PI * 2);
      ctx.fillStyle = toneColors(dotTone, palette.isDark).fg;
      // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
      ctx.fill();

      let rightX = x + width;
      if (item.meta) {
        ctx.font = `400 11px ${sans}`;
        const mt = truncateLine(ctx, item.meta, 90);
        const mw = ctx.measureText(mt).width;
        ctx.fillStyle = palette.meta;
        ctx.textBaseline = "middle";
        ctx.fillText(mt, rightX - mw, curY + rowH / 2);
        rightX -= mw + 10;
      }
      ctx.font = `500 13px ${sans}`;
      ctx.fillStyle = palette.ink;
      ctx.textBaseline = "middle";
      ctx.fillText(
        truncateLine(ctx, item.title, Math.max(40, rightX - (x + 16))),
        x + 16,
        curY + rowH / 2
      );
    }
    curY += rowH;
  }
  return curY - y;
}

function drawLoopWidget(
  env: DrawEnv,
  poster: WidgetPosterPayload,
  x: number,
  y: number,
  width: number,
  maxBottom: number
): number {
  const { ctx, palette, sans, dryRun } = env;
  const loop = poster.loop;
  let curY = y;
  curY += drawCardHeader(env, poster.title, x, curY, width, {
    dotColor: loop?.failed
      ? toneColors("error", palette.isDark).fg
      : toneColors("success", palette.isDark).fg,
  });
  curY += 12;

  const summary = loop?.summary?.trim() || "";
  if (summary) {
    ctx.font = `400 13px ${sans}`;
    const lineH = 20;
    const availLines = Math.max(
      1,
      Math.min(
        poster.size === "small" ? 5 : 6,
        Math.floor((maxBottom - curY - 26) / lineH)
      )
    );
    const lines = wrapSharePlainText(ctx, summary, width, availLines);
    if (!dryRun) {
      ctx.fillStyle = palette.inkSecondary;
      ctx.textBaseline = "alphabetic";
      for (let i = 0; i < lines.length; i += 1) {
        ctx.fillText(lines[i]!, x, curY + i * lineH + 13);
      }
    }
    curY += lines.length * lineH + 12;
  }

  if (loop?.statusText && curY + 18 <= maxBottom) {
    if (!dryRun) {
      ctx.font = `500 11.5px ${sans}`;
      ctx.fillStyle = loop.failed
        ? toneColors("error", palette.isDark).fg
        : palette.meta;
      ctx.textBaseline = "alphabetic";
      ctx.fillText(truncateLine(ctx, loop.statusText, width), x, curY + 12);
    }
    curY += 18;
  }
  return curY - y;
}

function drawWidgetContent(
  env: DrawEnv,
  poster: WidgetPosterPayload,
  x: number,
  y: number,
  width: number,
  maxBottom: number
): number {
  if (poster.kind === "declarative" && poster.declarative?.payload) {
    const rawPayload = poster.declarative.payload;
    if (!isDeclarativeViewPayload(rawPayload)) {
      return drawCardHeader(env, poster.title, x, y, width, {
        dotColor: env.palette.accent,
        iconUrl: poster.declarative.iconUrl,
      });
    }
    const root = rawPayload.view;
    const mergedState: ViewState = {
      ...rawPayload.state,
      ...(poster.declarative.answers
        ? sanitizeState(poster.declarative.answers)
        : undefined),
    };
    const isSurface = root.type === "surface";
    let curY = y;
    if (!isSurface) {
      curY += drawCardHeader(env, poster.title, x, curY, width, {
        dotColor: env.palette.accent,
        iconUrl: poster.declarative.iconUrl,
      });
      curY += 12;
    }
    const h = drawDeclarativeNode(
      env,
      root,
      mergedState,
      x,
      curY,
      width,
      maxBottom,
      poster.declarative.iconUrl
    );
    return curY + h - y;
  }
  if (poster.kind === "meetings") {
    return drawMeetingsWidget(env, poster, x, y, width, maxBottom);
  }
  if (poster.kind === "collabs") {
    return drawCollabsWidget(env, poster, x, y, width, maxBottom);
  }
  return drawLoopWidget(env, poster, x, y, width, maxBottom);
}

/* ---- Main Poster Renderer ------------------------------------------------- */

/**
 * Pure deterministic Canvas2D vector renderer for a Home Widget visual poster.
 * Shares the exact Swiss Editorial grid, Comma lockup and dual store QR plate
 * with `renderShareCardToCanvas`, with zero DOM cloning (`html2canvas`-free).
 */
export function renderWidgetPosterToCanvas(
  canvas: HTMLCanvasElement,
  options: WidgetPosterRenderOptions
): ShareCardDimensions {
  const scale = options.scale ?? 3;
  const ctx = canvas.getContext("2d");
  if (!ctx) {
    return {
      logicalWidth: SHARE_PAGE_WIDTH,
      logicalHeight: MIN_POSTER_HEIGHT,
      pixelWidth: SHARE_PAGE_WIDTH * scale,
      pixelHeight: MIN_POSTER_HEIGHT * scale,
      qr: shareCardQrRects(MIN_POSTER_HEIGHT),
    };
  }

  const { poster } = options;
  const sans = options.fontFamily?.trim() || SHARE_SANS_STACK;
  const palette = resolvePosterPalette(poster.theme, poster.systemAppearance);
  const isRegular = poster.size === "small";

  const cardWidth = isRegular ? REGULAR_CARD_SIDE : SHARE_CONTENT_WIDTH;
  const innerWidth = cardWidth - CARD_PAD * 2;

  useShareUnhintedText(ctx);

  let cardHeight: number;
  if (isRegular) {
    cardHeight = REGULAR_CARD_SIDE;
  } else {
    const measureEnv: DrawEnv = {
      ctx,
      palette,
      sans,
      mono: SHARE_MONO_STACK,
      size: poster.size,
      dryRun: true,
      loadedImages: options.loadedImages,
    };
    const measuredInner = drawWidgetContent(
      measureEnv,
      poster,
      0,
      0,
      innerWidth,
      LARGE_CARD_MAX_HEIGHT - CARD_PAD * 2
    );
    cardHeight = Math.ceil(
      Math.max(
        LARGE_CARD_MIN_HEIGHT,
        Math.min(LARGE_CARD_MAX_HEIGHT, measuredInner + CARD_PAD * 2)
      )
    );
  }

  const headerBottom = SHARE_HEADER_BASELINE + 4;
  const cardTopBase = headerBottom + 32;
  const naturalHeight = cardTopBase + cardHeight + 36 + SHARE_FOOTER_CHROME;
  const logicalHeight = Math.ceil(
    Math.max(MIN_POSTER_HEIGHT, Math.min(MAX_POSTER_HEIGHT, naturalHeight))
  );
  const freeSpace = Math.max(0, logicalHeight - naturalHeight);
  const cardY = Math.round(cardTopBase + freeSpace * 0.44);
  const cardX = Math.round((SHARE_PAGE_WIDTH - cardWidth) / 2);
  const qr = shareCardQrRects(logicalHeight);

  const pixelWidth = Math.round(SHARE_PAGE_WIDTH * scale);
  const pixelHeight = Math.round(logicalHeight * scale);
  canvas.width = pixelWidth;
  canvas.height = pixelHeight;

  ctx.save();
  ctx.scale(scale, scale);
  useShareUnhintedText(ctx);
  ctx.textAlign = "left";

  // 1. Poster ground (Plain or Space theme gradient).
  ctx.fillStyle = palette.paper;
  ctx.fillRect(0, 0, SHARE_PAGE_WIDTH, logicalHeight);
  if (palette.paperFoot) {
    const footGrad = ctx.createLinearGradient(0, 0, 0, logicalHeight);
    footGrad.addColorStop(0, `${palette.paperFoot}00`);
    footGrad.addColorStop(1, palette.paperFoot);
    ctx.fillStyle = footGrad;
    ctx.fillRect(0, 0, SHARE_PAGE_WIDTH, logicalHeight);
  }
  if (palette.paperRight) {
    const rightGrad = ctx.createLinearGradient(0, 0, SHARE_PAGE_WIDTH, 0);
    rightGrad.addColorStop(0, `${palette.paperRight}00`);
    rightGrad.addColorStop(1, palette.paperRight);
    ctx.fillStyle = rightGrad;
    ctx.fillRect(0, 0, SHARE_PAGE_WIDTH, logicalHeight);
  }

  // 2. Swiss header: comma.surf left, YYYY.MM.DD tabular mono right.
  ctx.textBaseline = "alphabetic";
  ctx.fillStyle = palette.inkSecondary;
  ctx.font = `500 10px ${sans}`;
  ctx.fillText("comma.surf", SHARE_MARGIN, SHARE_HEADER_BASELINE);
  ctx.fillStyle = palette.meta;
  ctx.font = `500 9.5px ${SHARE_MONO_STACK}`;
  drawShareTrackedText(
    ctx,
    options.dateLabel,
    SHARE_MARGIN + SHARE_CONTENT_WIDTH,
    SHARE_HEADER_BASELINE,
    0.4,
    "right"
  );

  // 3. Elevated Widget Card container (clean soft shadow + 0.5px hairline).
  ctx.save();
  shareRoundedRectPath(ctx, cardX, cardY, cardWidth, cardHeight, CARD_RADIUS);
  ctx.shadowColor = palette.isDark ? "rgba(0, 0, 0, 0.36)" : "rgba(15, 23, 42, 0.08)";
  ctx.shadowBlur = palette.isDark ? 28 : 22;
  ctx.shadowOffsetX = 0;
  ctx.shadowOffsetY = palette.isDark ? 12 : 8;
  ctx.fillStyle = palette.card;
  // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
  ctx.fill();
  ctx.restore();

  // Clip inner widget content strictly inside card rounded rect.
  ctx.save();
  shareRoundedRectPath(ctx, cardX, cardY, cardWidth, cardHeight, CARD_RADIUS);
  ctx.clip();

  const drawEnv: DrawEnv = {
    ctx,
    palette,
    sans,
    mono: SHARE_MONO_STACK,
    size: poster.size,
    dryRun: false,
    loadedImages: options.loadedImages,
  };
  drawWidgetContent(
    drawEnv,
    poster,
    cardX + CARD_PAD,
    cardY + CARD_PAD,
    innerWidth,
    cardY + cardHeight - CARD_PAD
  );
  ctx.restore();

  // Crisp 0.5px hairline border over card edge.
  ctx.save();
  shareRoundedRectPath(ctx, cardX, cardY, cardWidth, cardHeight, CARD_RADIUS);
  ctx.strokeStyle = palette.cardBorder;
  ctx.lineWidth = 0.5;
  ctx.stroke();
  ctx.restore();

  // 4. Swiss Footer: widget title, Comma lockup, dual QR plate.
  const footerTop = logicalHeight - SHARE_FOOTER_CHROME + SHARE_FOOTER_GAP;
  const brandWidth = SHARE_COLUMN * 2 + SHARE_GUTTER;
  const footerTitle = poster.title.trim();
  if (footerTitle) {
    ctx.fillStyle = palette.ink;
    ctx.font = `500 12px ${sans}`;
    ctx.textBaseline = "alphabetic";
    const titleLines = wrapSharePlainText(ctx, footerTitle, brandWidth, 2);
    let titleBaseline = footerTop + 12;
    for (const line of titleLines) {
      ctx.fillText(line, SHARE_MARGIN, titleBaseline);
      titleBaseline += 17;
    }
  }

  const lockupHeight = 16;
  drawShareLockup(
    ctx,
    SHARE_MARGIN,
    qr.ios.y + SHARE_QR_SIDE - lockupHeight,
    lockupHeight,
    palette.ink
  );

  // Dual store QR plate (dark surface + light dots on dark posters, crisp white/ink on light posters).
  shareRoundedRectPath(
    ctx,
    SHARE_PLATE_X,
    footerTop,
    SHARE_PLATE_RIGHT - SHARE_PLATE_X,
    SHARE_PLATE_HEIGHT,
    6
  );
  ctx.fillStyle = palette.plate;
  // oxlint-disable-next-line unicorn/no-array-callback-reference -- CanvasRenderingContext2D.fill(), not Array.prototype.fill
  ctx.fill();
  ctx.strokeStyle = palette.plateBorder;
  ctx.lineWidth = 0.5;
  ctx.stroke();

  if (options.iosQr) {
    drawShareQr(ctx, options.iosQr, {
      x: qr.ios.x,
      y: qr.ios.y,
      side: SHARE_QR_SIDE,
      logo: "apple",
      color: palette.qrInk,
    });
  }
  if (options.androidQr) {
    drawShareQr(ctx, options.androidQr, {
      x: qr.android.x,
      y: qr.android.y,
      side: SHARE_QR_SIDE,
      logo: "android",
      color: palette.qrInk,
    });
  }

  ctx.restore();

  return {
    logicalWidth: SHARE_PAGE_WIDTH,
    logicalHeight,
    pixelWidth,
    pixelHeight,
    qr,
  };
}
