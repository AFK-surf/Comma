import {
  CIR_MAX_LIST_ITEMS,
  CIR_MAX_RENDERED_NODES,
  cirHasExplicitMedium,
  cirToBool,
  cirToNum,
  cirToStr,
  evalCirExpr,
  initCirState,
  isCirStateWithinBudget,
  isValidCirStateKey,
  normalizeToCir,
  persistableCirState,
  runCirHandler,
  validateCirPayload,
  type CirEnv,
  type CirExprRef,
  type CirNode,
  type CirPayload,
  type CirState,
  type CirSvgShape,
  type CirValue,
  chartDomain,
  chartTicks,
  dotRows,
  emphasisRuns,
  facePile,
  figureSize,
  figureWidth,
  figureWords,
  formatFigure,
  formatFiniteNumber,
  gaugePath,
  gaugeTall,
  iconTone,
  isCurrencySign,
  isMicroChart,
  isPublicHttpsIconUrl,
  isTileSize,
  microChart,
  monotonePath,
  partTone,
  resolveMatchCase,
  resolveNumericValue,
  rowMarks,
  segmentShares,
  stacksValues,
  stepNumber,
  textEms,
  textLines,
  tightUnit,
  VIEW_ROOM,
  type DeclarativeUiPayload,
  type ViewBrand,
  type ViewGlyph,
  type ViewIcon,
  type ViewListItem,
  type ViewNode,
  type ViewPerson,
  type ViewSize,
  type ViewState,
  type ViewStatus,
  type ViewTableCell,
  type ViewTone,
} from "@comma/chat-contract/dynamic-ui-view";
import {
  CirActionButton,
  CirClockView,
  CirInputView,
  CirLinkCardView,
  CirMediaView,
  CirSplitOrSwipeDiff,
  CirStreamingTail,
  CirSvgView,
  useCirClock,
  useCirMediaSrc,
} from "./CirUiPrimitives";
import {
  RollingNumberView,
  useRollingNumber,
  type RollingSlotEntry,
} from "./RollingNumber";
import { isSafeCirMediaSrc } from "@comma/chat-contract/dynamic-ui-view";
import { useCommaMessages } from "@comma/i18n/react";
import { Avatar } from "@comma/ui/components/avatar";
import { Badge, type BadgeColor } from "@comma/ui/components/Badge";
import { Button, ButtonGroup } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { Collapse, CollapseContent } from "@comma/ui/components/collapse";
import {
  AirplaneIcon,
  BellIcon,
  BranchIcon,
  CalendarIcon,
  CarIcon,
  CheckIcon,
  ChevronDownSmallIcon,
  ChevronLeftSmallIcon,
  ChevronRightSmallIcon,
  CircleCheckFilledIcon,
  CircleCheckIcon,
  CircleDashedIcon,
  CircleInfoIcon,
  CircleXFilledIcon,
  ClockIcon,
  CloudIcon,
  CloudySunIcon,
  FileTextIcon,
  GitCommitIcon,
  LoadingCircleIcon,
  MapPinIcon,
  MergedIcon,
  MessageCircleIcon,
  MinusIcon,
  MoonIcon,
  PeopleGroupIcon,
  PlusIcon,
  PullRequestIcon,
  RainIcon,
  RecordIcon,
  ShoppingBagIcon,
  SnowIcon,
  SunIcon,
  TagLabelIcon,
  TrainIcon,
} from "@comma/ui/components/icons";
import { viewBrandLogos } from "@comma/ui/components/provider-brand-logos";
import { Slider } from "@comma/ui/components/slider";
import { ToastWarningIcon } from "@comma/ui/components/toast/ToastIcons";
import { Toggle } from "@comma/ui/components/toggle";
import { cx } from "@comma/ui/components/utils";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import {
  Component,
  createContext,
  memo,
  useCallback,
  useContext,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ComponentType,
  type ReactNode,
  type RefObject,
} from "react";

class CirErrorBoundary extends Component<
  {
    summary: string;
    resetKey: unknown;
    onError?: (reason: string) => void;
    children: ReactNode;
  },
  { failed: boolean; lastKey: unknown }
> {
  state = { failed: false, lastKey: this.props.resetKey };
  static getDerivedStateFromError() {
    return { failed: true };
  }
  static getDerivedStateFromProps(
    props: { resetKey: unknown },
    state: { failed: boolean; lastKey: unknown }
  ) {
    if (props.resetKey !== state.lastKey) {
      return { failed: false, lastKey: props.resetKey };
    }
    return null;
  }
  componentDidCatch(err: Error) {
    this.props.onError?.(err?.message || "CIR render error");
  }
  render() {
    if (this.state.failed) {
      return <span className="text-sm text-secondary">{this.props.summary}</span>;
    }
    return this.props.children;
  }
}
import { workspaceTint } from "../../TeamWorkspaceAvatar";

type Props = {
  payload: CirPayload | DeclarativeUiPayload;
  savedStateJson?: string | null | undefined;
  /** Where the view is drawn. In a tile (`regular`, `large`) it fills the host's box. */
  size?: ViewSize | undefined;
  locale: string;
  timeZone?: string | undefined;
  onSaveState: (state: ViewState) => void;
  /** `asker` tells the control that asked from the view's others. */
  onRequest: (proposal: string, asker: string) => void;
  onOpenLink: (url: string) => void;
  /** Opens the tile as a workspace. Without it a view shows no `expand` action. */
  onExpand?: (() => void) | undefined;
  /** Triggers silent in-place refresh on a Home widget. Without it a view shows no `refresh` action. */
  onRefresh?: (() => void) | undefined;
  /** True while this Home widget has an in-flight silent refresh; disables in-card refresh buttons with inline progress. */
  refreshing?: boolean | undefined;
  /**
   * It stands in a region with a colour of its own, a Space's: a drawing takes
   * that hue (`--comma-theme-h`) where it names no tone, and so does the accent.
   */
  themed?: boolean | undefined;
  onError: (reason: string) => void;
};

/**
 * A drag or a run of presses changes the state many times a second. The view
 * follows each change at once; the account store gets the last one after the
 * changes pause, so it is written once per gesture, not once per frame.
 */
const SAVE_SETTLE_MS = 160;

const GAP: Record<string, string> = {
  xs: "gap-xs",
  sm: "gap-sm",
  md: "gap-md",
  lg: "gap-lg",
};

const GAP_PX: Record<string, number> = { xs: 4, sm: 6, md: 8, lg: 12 };

/** The tallest a well of figures grows, `tw(28)`: what one cell has under its head, and the well's reach to its foot. */
const WELL_MOST = 112;

const TONE_TEXT: Record<ViewTone, string> = {
  neutral: "text-secondary",
  brand: "text-brand-secondary",
  info: "text-utility-blue-700",
  success: "text-success-primary",
  warning: "text-warning-primary",
  error: "text-error-primary",
};

const TONE_BADGE: Record<ViewTone, BadgeColor> = {
  neutral: "gray",
  brand: "brand",
  info: "blue",
  success: "success",
  warning: "warning",
  error: "error",
};

/** A glyph's ink: the graphic's own colours, a step brighter than words take. */
const ICON_INK: Record<ViewTone, string> = {
  neutral: "text-fg-tertiary",
  brand: "text-(--dv-accent)",
  info: "text-blue-500",
  success: "text-fg-success-primary",
  warning: "text-fg-warning-primary",
  error: "text-fg-error-primary",
};

/**
 * The one warm accent for what matters now (the latest point, an overlap, the
 * sun): vermilion, the error red warmed by the warning orange. Pion:
 * `duv_accent`.
 */
const ACCENT =
  "[--dv-accent:color-mix(in_srgb,var(--color-fg-error-primary)_60%,var(--color-fg-warning-primary))]";

/**
 * The accent in a themed region: its hue, as deep as reads on a card in either
 * scheme, and as pale as a pale theme is (0.015: a Space's full gain). Pion:
 * `duv_themed_accent`.
 */
const THEMED_ACCENT =
  "[--dv-accent:oklch(0.55_calc(0.13*min(1,var(--comma-theme-c)/0.015))_var(--comma-theme-h))] dark:[--dv-accent:oklch(0.74_calc(0.11*min(1,var(--comma-theme-c)/0.015))_var(--comma-theme-h))]";

/** Ink at a share: the graphic language's lines, tracks and fills. */
const ink = (pct: number) =>
  `color-mix(in srgb, var(--color-text-primary) ${pct}%, transparent)`;

/**
 * A widget's button: a full pill, solid in the ink (`primary`), words alone
 * (`ghost`) or a clean outline. Pion: `duv_pill_button`.
 */
const PILL: Record<string, string> = {
  primary:
    "rounded-full border-0 bg-[var(--color-text-primary)] px-lg text-[var(--color-bg-popup-secondary)] shadow-none hover:bg-[color-mix(in_srgb,var(--color-text-primary)_86%,var(--color-bg-popup-secondary))]",
  ghost:
    "rounded-full border-0 bg-transparent px-lg text-primary shadow-none hover:bg-[color-mix(in_srgb,var(--color-text-primary)_5%,transparent)]",
  secondary:
    "rounded-full border border-[color-mix(in_srgb,var(--color-text-primary)_12%,transparent)] bg-transparent px-lg text-primary shadow-none hover:bg-[color-mix(in_srgb,var(--color-text-primary)_5%,transparent)] dark:border-[color-mix(in_srgb,var(--color-text-primary)_18%,transparent)]",
};

/** The glyph each `icon` name draws; a service's name draws its logo instead. */
const ICONS: Record<ViewGlyph, ComponentType<{ className?: string }>> = {
  sun: SunIcon,
  moon: MoonIcon,
  cloud: CloudIcon,
  "partly-cloudy": CloudySunIcon,
  rain: RainIcon,
  snow: SnowIcon,
  clock: ClockIcon,
  calendar: CalendarIcon,
  location: MapPinIcon,
  bell: BellIcon,
  check: CheckIcon,
  info: CircleInfoIcon,
  tag: TagLabelIcon,
  train: TrainIcon,
  airplane: AirplaneIcon,
  car: CarIcon,
  "shopping-bag": ShoppingBagIcon,
  "git-pr": PullRequestIcon,
  "git-merge": MergedIcon,
  "git-commit": GitCommitIcon,
  "git-branch": BranchIcon,
  "circle-dot": RecordIcon,
  "file-text": FileTextIcon,
  users: PeopleGroupIcon,
  "message-square": MessageCircleIcon,
  "check-circle": CircleCheckIcon,
  "alert-circle": ToastWarningIcon,
};

const ICON_ALIASES: Record<string, ViewIcon> = {
  "git-pull-request": "git-pr",
  gcal: "google-calendar",
  "calendar-google": "google-calendar",
  stillfail: "monoid",
  "still.fail": "monoid",
  "still-fail": "monoid",
};

const TONE_ALIASES: Record<string, ViewTone> = {
  neutral: "neutral",
  muted: "neutral",
  brand: "brand",
  accent: "brand",
  info: "info",
  success: "success",
  positive: "success",
  warning: "warning",
  error: "error",
  danger: "error",
};

function normalizeViewTone(raw: unknown): ViewTone | undefined {
  if (typeof raw !== "string") return undefined;
  return TONE_ALIASES[raw.trim().toLowerCase()];
}

function normalizeViewStatus(raw: unknown): ViewStatus | undefined {
  if (typeof raw !== "string") return undefined;
  const v = raw.trim().toLowerCase();
  if (
    v === "done" ||
    v === "active" ||
    v === "waiting" ||
    v === "failed" ||
    v === "todo"
  ) {
    return v;
  }
  return undefined;
}

function normalizeViewIcon(raw: unknown): ViewIcon | undefined {
  if (typeof raw !== "string") return undefined;
  const trimmed = raw.trim();
  if (isPublicHttpsIconUrl(trimmed)) {
    return trimmed as ViewIcon;
  }
  const key = trimmed.toLowerCase();
  const mapped = ICON_ALIASES[key] ?? key;
  if (Object.hasOwn(LOGOS, mapped) || Object.hasOwn(ICONS, mapped)) {
    return mapped as ViewIcon;
  }
  return undefined;
}

const LOGOS: Record<ViewBrand, ComponentType<{ className?: string }>> = viewBrandLogos;

/** One glyph and, by `partTone`, one colour for each `status`. Pion: `duv_status_node`. */
const STATUS_ICONS: Record<ViewStatus, ComponentType<{ className?: string }>> = {
  done: CircleCheckFilledIcon,
  active: LoadingCircleIcon,
  waiting: ToastWarningIcon,
  failed: CircleXFilledIcon,
  todo: CircleDashedIcon,
};

const STATUS_INK: Record<ViewStatus, string> = {
  done: "text-fg-success-primary",
  active: "text-blue-500",
  waiting: "text-fg-warning-primary",
  failed: "text-fg-error-primary",
  todo: "text-fg-quaternary",
};

/** A `status` as its glyph alone, read out by its name. */
function StatusGlyph({ status }: { status: ViewStatus }) {
  const messages = useCommaMessages();
  const Icon = STATUS_ICONS[status];
  const names: Record<ViewStatus, () => string> = {
    done: messages.tasks_done,
    active: messages.tasks_in_progress,
    waiting: messages.tasks_activity_waiting,
    failed: messages.tasks_activity_failed,
    todo: messages.chat_ui_status_todo,
  };
  return (
    <span
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a glyph drawn as a shape, read out by its label.
      role="img"
      aria-label={names[status]()}
      className={cx("flex shrink-0 items-center [&_svg]:size-4", STATUS_INK[status])}
    >
      <Icon />
    </span>
  );
}

/** A pill in the part's tone, its status's glyph before the words. */
function StatusBadge({
  part,
  className,
  children,
}: {
  part: { tone?: ViewTone; status?: ViewStatus };
  className?: string | undefined;
  children: string;
}) {
  const Icon = part.status ? STATUS_ICONS[part.status] : undefined;
  return (
    <Badge
      color={TONE_BADGE[partTone(part) ?? "neutral"]}
      size="sm"
      // (a glyph's own margin stands in for part of the padding on its side)
      className={cx(Icon && "gap-xs pl-sm [&_svg]:size-3", className)}
    >
      {Icon ? <Icon /> : null}
      {children}
    </Badge>
  );
}

/** An `icon`: a public `https://` App Logo, a service's logo in its own colours, or a glyph in the part's tone. */
function ViewMark({
  icon,
  tone,
  size = "tile",
}: {
  icon: ViewIcon;
  tone: ViewTone | undefined;
  size?: "tile" | "card";
}) {
  const [failedUrl, setFailedUrl] = useState<string | null>(null);
  if (isPublicHttpsIconUrl(icon)) {
    const box = size === "card" ? "size-5 rounded-[5px]" : "size-4 rounded-[4px]";
    const failed = failedUrl === icon;
    return (
      <span
        aria-hidden
        data-widget-icon-url={failed ? "fallback" : icon}
        className={cx(
          "inline-flex shrink-0 items-center justify-center overflow-hidden bg-tertiary ring-[0.5px] ring-inset ring-black/10 dark:ring-white/10",
          box
        )}
      >
        {failed ? (
          <CircleInfoIcon className="size-3.5 text-fg-tertiary" />
        ) : (
          <img
            src={icon}
            alt=""
            referrerPolicy="no-referrer"
            decoding="async"
            className="size-full object-cover"
            onError={() => setFailedUrl(icon)}
          />
        )}
      </span>
    );
  }
  const Logo = Object.hasOwn(LOGOS, icon) ? LOGOS[icon as ViewBrand] : undefined;
  const Icon = Logo ?? ICONS[icon as ViewGlyph];
  if (!Icon) return null;
  const named = iconTone(icon, tone);
  return (
    <span
      aria-hidden
      className={cx(
        "flex items-center",
        Logo
          ? "text-primary"
          : named && named !== "neutral"
            ? ICON_INK[named]
            : "text-fg-tertiary"
      )}
    >
      <Icon />
    </span>
  );
}

/**
 * People by name or `{ name, src? }`: each a 20px circle of their photo (safe URL,
 * graceful initials fallback on missing/failed load) or initials in a deterministic
 * tint, laid over one another with a `+N` badge beyond 3. Pion: `duv_faces_node`.
 */
function normalizeFace(person: ViewPerson): { name: string; src?: string } | null {
  if (typeof person === "string") {
    const name = person.trim();
    return name ? { name } : null;
  }
  if (person && typeof person === "object") {
    const name = typeof person.name === "string" ? person.name.trim() : "";
    const src =
      typeof person.src === "string" && isSafeCirMediaSrc(person.src)
        ? person.src
        : undefined;
    if (!name && !src) return null;
    return { name: name || "?", ...(src ? { src } : {}) };
  }
  return null;
}

function FaceAvatar({ person }: { person: { name: string; src?: string } }) {
  const resolvedSrc = useCirMediaSrc(person.src);
  return (
    <Avatar
      size="xs"
      name={person.name}
      src={resolvedSrc}
      tint={workspaceTint(person.name)}
    />
  );
}

function Faces({ people }: { people: readonly ViewPerson[] }) {
  const normalized = people
    .map((p) => normalizeFace(p))
    .filter((p): p is { name: string; src?: string } => p !== null);
  if (normalized.length === 0) return null;
  const { shown, more } = facePile(normalized);
  return (
    <span
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- several circles read out as one, by their names.
      role="img"
      aria-label={normalized.map((p) => p.name).join(", ")}
      className={cx(
        "flex shrink-0 items-center [&>span]:size-5 [&>span>img]:size-5 [&>span>span]:size-5 [&>span>span]:text-[9px] [&>span>span]:leading-none",
        normalized.length > 1 &&
          "-space-x-xxs [&>span]:rounded-full [&>span]:ring-[1.5px] [&>span]:ring-[var(--color-bg-popup-secondary)]"
      )}
    >
      {shown.map((person, idx) => (
        <FaceAvatar key={`${person.name}-${idx}`} person={person} />
      ))}
      {more > 0 ? (
        <span aria-hidden>
          <span className="flex items-center justify-center rounded-full bg-quaternary font-semibold text-secondary">
            +{more}
          </span>
        </span>
      ) : null}
    </span>
  );
}

const CLAMP: Record<number, string> = {
  1: "line-clamp-1",
  2: "line-clamp-2",
  3: "line-clamp-3",
  4: "line-clamp-4",
  5: "line-clamp-5",
  6: "line-clamp-6",
};

/** Whether the surface around is set close (`density`): a tile always is unless told. */
const Compact = createContext(false);

/** The largest type a figure drawn here takes; 0 where its size alone says. */
const FigureCap = createContext<number>(0);

/** Whether figures drawn here stand on one line at the foot of their row. */
const Level = createContext(false);

/** The width the parts drawn here are laid out for. */
const Room = createContext(0);

/** Shared `lead` column width (px) for sibling `List` nodes within one alignment scope; `null` outside a scope. */
const LeadRail = createContext<number | null>(null);
const LeadFontRev = createContext<number>(0);

const LEAD_MIN_WIDTH = 40;
const LEAD_MAX_SMALL = 72;
const LEAD_MAX_REGULAR = 96;
const LEAD_MEASURE_CACHE_MAX = 512;
const DEFAULT_LEAD_FONT_FAMILY =
  'Inter, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif';

let leadMeasureCtx: CanvasRenderingContext2D | null | undefined;
let leadGraphemeSegmenter: Intl.Segmenter | null | undefined;
let leadFontSpecGen = -1;
let leadFontSpecEpoch = 0;
let cachedLeadFontSpec: { fontFamily: string; fontSizePx: number } = {
  fontFamily: DEFAULT_LEAD_FONT_FAMILY,
  fontSizePx: 12,
};
const leadWidthCache = new Map<string, number>();

function invalidateLeadWidthCache(): void {
  leadWidthCache.clear();
  leadFontSpecEpoch += 1;
}

function getLeadMeasureCtx(): CanvasRenderingContext2D | null {
  if (leadMeasureCtx !== undefined) return leadMeasureCtx;
  if (
    typeof document === "undefined" ||
    (typeof navigator !== "undefined" && /jsdom/i.test(navigator.userAgent))
  ) {
    leadMeasureCtx = null;
    return null;
  }
  try {
    const canvas = document.createElement("canvas");
    leadMeasureCtx = canvas.getContext("2d");
  } catch {
    leadMeasureCtx = null;
  }
  return leadMeasureCtx;
}

function getLeadFontSpec(): { fontFamily: string; fontSizePx: number } {
  if (leadFontSpecGen === leadFontSpecEpoch) return cachedLeadFontSpec;
  let fontFamily = DEFAULT_LEAD_FONT_FAMILY;
  let fontSizePx = 12;
  if (typeof document !== "undefined") {
    try {
      if (document.body) {
        const ff = getComputedStyle(document.body).fontFamily.trim();
        if (ff) fontFamily = ff;
      }
      if (document.documentElement) {
        const rootFs = parseFloat(getComputedStyle(document.documentElement).fontSize);
        if (Number.isFinite(rootFs) && rootFs > 0) {
          fontSizePx = Math.round(rootFs * 0.75 * 100) / 100;
        }
      }
    } catch {
      // ignore in restricted environments
    }
  }
  cachedLeadFontSpec = { fontFamily, fontSizePx };
  leadFontSpecGen = leadFontSpecEpoch;
  return cachedLeadFontSpec;
}

function isWideGrapheme(segment: string): boolean {
  const cp = segment.codePointAt(0);
  if (cp === undefined) return false;
  // Emoji / Extended Pictographic / CJK Unified / Fullwidth forms
  return (
    (cp >= 0x1100 && cp <= 0x11ff) ||
    (cp >= 0x2e80 && cp <= 0x9fff) ||
    (cp >= 0xac00 && cp <= 0xd7af) ||
    (cp >= 0xf900 && cp <= 0xfaff) ||
    (cp >= 0xfe10 && cp <= 0xfe6f) ||
    (cp >= 0xff00 && cp <= 0xff60) ||
    (cp >= 0xffe0 && cp <= 0xffe6) ||
    cp >= 0x1f000
  );
}

function measureLeadFallbackGraphemes(normalized: string): number {
  if (leadGraphemeSegmenter === undefined) {
    leadGraphemeSegmenter =
      typeof Intl !== "undefined" && "Segmenter" in Intl
        ? new Intl.Segmenter(undefined, { granularity: "grapheme" })
        : null;
  }
  let width = 0;
  if (leadGraphemeSegmenter) {
    for (const { segment } of leadGraphemeSegmenter.segment(normalized)) {
      if (segment === " " || segment === ":" || segment === "." || segment === "·") {
        width += 3.5;
      } else if (segment === "0") {
        width += 7.5;
      } else if (isWideGrapheme(segment)) {
        width += 12;
      } else {
        width += 7;
      }
    }
  } else {
    for (const ch of normalized) {
      width += isWideGrapheme(ch) ? 12 : 7;
    }
  }
  return Math.ceil(width) + 1;
}

/** Measures `lead` text width in px matching `text-xs tabular-nums` using real Canvas font metrics (jsdom grapheme fallback). */
function measureLeadTextWidth(text: string): number {
  const trimmed = text.trim();
  if (!trimmed) return 0;
  // Normalize digits to '0' to match CSS `font-variant-numeric: tabular-nums`.
  const normalized = trimmed.replace(/[0-9]/g, "0");
  const ctx = getLeadMeasureCtx();
  const fontsReady =
    typeof document === "undefined" ||
    !document.fonts ||
    document.fonts.status === "loaded";
  const spec = ctx ? getLeadFontSpec() : { fontFamily: "", fontSizePx: 12 };
  const cacheKey = `${spec.fontFamily}\0${spec.fontSizePx}\0${normalized}`;
  if (fontsReady) {
    const cached = leadWidthCache.get(cacheKey);
    if (cached !== undefined) return cached;
  }

  let measured: number;
  if (ctx) {
    ctx.font = `400 ${spec.fontSizePx}px ${spec.fontFamily}`;
    measured = Math.ceil(ctx.measureText(normalized).width) + 1;
  } else {
    measured = measureLeadFallbackGraphemes(normalized);
  }
  if (fontsReady) {
    if (leadWidthCache.size >= LEAD_MEASURE_CACHE_MAX) {
      leadWidthCache.clear();
    }
    leadWidthCache.set(cacheKey, measured);
  }
  return measured;
}

function clampLeadWidth(rawWidth: number, size: ViewSize, room: number): number {
  if (rawWidth <= 0) return 0;
  const isSmall = size === "small";
  const hardCap = isSmall ? LEAD_MAX_SMALL : LEAD_MAX_REGULAR;
  const ratio = isSmall ? 0.45 : 0.32;
  const roomCap = room > 0 ? Math.floor(room * ratio) : hardCap;
  const maxLead = Math.max(LEAD_MIN_WIDTH, Math.min(hardCap, roomCap));
  return Math.max(LEAD_MIN_WIDTH, Math.min(maxLead, rawWidth));
}

function listLeadScanLimit(size: ViewSize): number {
  if (size === "small") return 3;
  if (size === "medium") return 5;
  return CIR_MAX_LIST_ITEMS;
}

/** Single source of truth for visible `List` entries (`each` -> `props.items` -> `children`, `when` filter, `CIR_MAX_LIST_ITEMS` cap). */
function resolveCirListEntries(
  cir: CirPayload,
  node: CirNode,
  env: CirEnv
): Array<{ itemNode: CirNode; itemEnv: CirEnv }> {
  const p = node.props ?? {};
  const entries: Array<{ itemNode: CirNode; itemEnv: CirEnv }> = [];
  if (node.each) {
    const listVal = evalCirExpr(cir, node.each.listExpr, env).value;
    const tpl = cir.nodes[node.each.templateNode];
    if (Array.isArray(listVal) && tpl) {
      const lim = Math.min(listVal.length, CIR_MAX_LIST_ITEMS);
      for (let i = 0; i < lim; i++) {
        const itemEnv: CirEnv = { ...env, item: listVal[i] ?? null, index: i };
        if (cirWhen(cir, itemEnv, tpl)) {
          entries.push({ itemNode: tpl, itemEnv });
        }
      }
    }
  } else if (Array.isArray(p.items)) {
    const lim = Math.min(p.items.length, CIR_MAX_LIST_ITEMS);
    for (let i = 0; i < lim; i++) {
      const rawItem = p.items[i] as Record<string, unknown> | undefined;
      if (!rawItem || typeof rawItem !== "object") continue;
      const synthetic: CirNode = {
        type: "Item",
        props: rawItem,
        ...(typeof rawItem.when === "number" ? { when: rawItem.when } : {}),
        ...(typeof rawItem.onPress === "number" ? { onPress: rawItem.onPress } : {}),
      };
      if (cirWhen(cir, env, synthetic)) {
        entries.push({ itemNode: synthetic, itemEnv: env });
      }
    }
  } else {
    const kids = node.children ?? [];
    for (let i = 0; i < kids.length && entries.length < CIR_MAX_LIST_ITEMS; i++) {
      const child = cir.nodes[kids[i]!];
      if (child && cirWhen(cir, env, child)) {
        entries.push({ itemNode: child, itemEnv: env });
      }
    }
  }
  return entries;
}

function measureListEntriesLeadWidth(
  cir: CirPayload,
  entries: ReadonlyArray<{ itemNode: CirNode; itemEnv: CirEnv }>,
  size: ViewSize
): number {
  const scanLim = listLeadScanLimit(size);
  const square = size === "small";
  let maxW = 0;
  let taken = 0;
  for (let i = 0; i < entries.length && taken < scanLim; i++) {
    const { itemNode, itemEnv } = entries[i]!;
    if (itemNode.type !== "Item") continue;
    taken += 1;
    const rawLead = itemNode.props?.lead;
    if (rawLead === undefined) continue;
    const text = cirStr(cir, itemEnv, rawLead).trim();
    if (!text) continue;
    const display = square ? spanStart(text) : text;
    const w = measureLeadTextWidth(display);
    if (w > maxW) maxW = w;
  }
  return maxW;
}

function isCirCollapseOpen(
  node: CirNode,
  nodePath: string,
  env: CirEnv,
  localUi: Record<string, string | boolean>
): boolean {
  const p = node.props ?? {};
  const localVal = localUi[nodePath];
  const localOpen = typeof localVal === "boolean" ? localVal : Boolean(p.open);
  const bind = typeof p.bind === "string" ? p.bind : undefined;
  const bound = bind ? env.state[bind] : undefined;
  return bound !== undefined ? cirToBool(bound) : localOpen;
}

/**
 * Computes the shared `lead` rail width for one alignment scope.
 * Penetrates `Stack`, `Inset`, matched `Match`, all visible `Tab`s in `Tabs`, and currently open `Collapse`.
 * Stops at width-splitting / isolated boundaries (`Surface`, `Grid`, `Row`, `Diff`).
 */
function computeCirScopeLeadWidth(
  cir: CirPayload,
  rootNode: CirNode,
  rootPath: string,
  env: CirEnv,
  localUi: Record<string, string | boolean>,
  room: number,
  includeSelf = false,
  preResolvedEntries: ReadonlyArray<CirChildEntry> | null = null
): number {
  let maxRaw = 0;
  let visited = 0;

  const visitChildren = (
    node: CirNode,
    path: string,
    curEnv: CirEnv,
    depth: number
  ) => {
    if (depth > CIR_TREE_MAX_DEPTH || visited >= CIR_MAX_RENDERED_NODES) return;
    if (node.each) {
      const listVal = evalCirExpr(cir, node.each.listExpr, curEnv).value;
      const tpl = cir.nodes[node.each.templateNode];
      if (!Array.isArray(listVal) || !tpl) return;
      const lim = Math.min(listVal.length, CIR_MAX_LIST_ITEMS);
      for (let i = 0; i < lim; i++) {
        visitNode(
          tpl,
          `${path}#${i}`,
          { ...curEnv, item: listVal[i] ?? null, index: i },
          depth + 1
        );
      }
      return;
    }
    const kids = node.children ?? [];
    for (let i = 0; i < kids.length; i++) {
      const child = cir.nodes[kids[i]!];
      if (child) visitNode(child, `${path}.${i}`, curEnv, depth + 1);
    }
  };

  const visitNode = (node: CirNode, path: string, curEnv: CirEnv, depth: number) => {
    if (depth > CIR_TREE_MAX_DEPTH || visited >= CIR_MAX_RENDERED_NODES) return;
    visited += 1;
    if (!cirWhen(cir, curEnv, node)) return;

    switch (node.type) {
      case "Item": {
        const rawLead = node.props?.lead;
        if (rawLead !== undefined) {
          const text = cirStr(cir, curEnv, rawLead).trim();
          if (text) {
            const display = curEnv.size === "small" ? spanStart(text) : text;
            const w = measureLeadTextWidth(display);
            if (w > maxRaw) maxRaw = w;
          }
        }
        return;
      }
      case "List": {
        const entries = resolveCirListEntries(cir, node, curEnv);
        const w = measureListEntriesLeadWidth(cir, entries, curEnv.size);
        if (w > maxRaw) maxRaw = w;
        return;
      }
      case "Surface":
      case "Grid":
      case "Row":
      case "Diff":
        // Isolated alignment scope boundary: never leak inner `List` leads into outer scope.
        return;
      case "Match": {
        const target = resolveMatchCase(node.cases, curEnv.size);
        if (target === undefined) return;
        const list = Array.isArray(target) ? target : [target];
        for (let i = 0; i < list.length; i++) {
          const child = cir.nodes[list[i]!];
          if (child) visitNode(child, `${path}.m${i}`, curEnv, depth + 1);
        }
        return;
      }
      case "Tabs": {
        const kids = node.children ?? [];
        for (let i = 0; i < kids.length; i++) {
          const tab = cir.nodes[kids[i]!];
          if (!tab || tab.type !== "Tab" || !cirWhen(cir, curEnv, tab)) continue;
          visitChildren(tab, `${path}.t${i}`, curEnv, depth + 1);
        }
        return;
      }
      case "Collapse": {
        if (!isCirCollapseOpen(node, path, curEnv, localUi)) return;
        visitChildren(node, path, curEnv, depth + 1);
        return;
      }
      case "Stack":
      case "Inset":
      case "Tab": {
        visitChildren(node, path, curEnv, depth + 1);
        return;
      }
      default:
        return;
    }
  };

  if (preResolvedEntries) {
    for (const entry of preResolvedEntries) {
      const child = cir.nodes[entry.idx];
      if (child) visitNode(child, entry.path, env, 0);
    }
  } else if (includeSelf) {
    visitNode(rootNode, rootPath, env, 0);
  } else {
    visitChildren(rootNode, rootPath, env, 0);
  }
  return clampLeadWidth(maxRaw, env.size, room);
}

/** Whether a visual stands in a Medium tile's right side-by-side column. */
const MediumSideVisual = createContext(false);

/** Enclosing tile body used to hide overflowing parts whole inside tiles. */
const TileClip = createContext<{
  bodyRef: RefObject<HTMLDivElement | null>;
  sunk: number;
} | null>(null);

/** Enclosing tile surface reporter for non-paginated List/Table dropped rows (zero silent drops). */
const TileDroppedRows = createContext<((key: string, count: number) => void) | null>(
  null
);

/** A 0.5 px rule seen on the card in either theme. */
const RULE =
  "border-[color-mix(in_srgb,var(--color-text-primary)_8%,transparent)] dark:border-[color-mix(in_srgb,var(--color-text-primary)_10%,transparent)]";

/** A range's fill: the ink, bold and plain, or the accent / tone the author names. */
const TONE_FILL: Record<ViewTone, string> = {
  neutral:
    "bg-[color-mix(in_srgb,var(--color-text-primary)_86%,transparent)] dark:bg-[color-mix(in_srgb,var(--color-text-primary)_80%,transparent)]",
  brand: "bg-(--dv-accent)",
  info: "bg-blue-500",
  success: "bg-fg-success-primary",
  warning: "bg-fg-warning-primary",
  error: "bg-fg-error-primary",
};

const SVG_INK: Record<string, string> = {
  neutral: ink(86),
  muted: ink(40),
  brand: "var(--dv-accent)",
  info: "var(--color-blue-500)",
  success: "var(--color-fg-success-primary)",
  warning: "var(--color-fg-warning-primary)",
  error: "var(--color-fg-error-primary)",
};

/** The view stands in a region with a colour of its own (`themed`). */
const Themed = createContext(false);

/** The colour a drawing takes: its own tone's, the region's, or the ink. */
const useHue = (tone: ViewTone | undefined) => {
  const themed = useContext(Themed);
  const named = tone ?? (themed ? "brand" : undefined);
  return {
    toned: named !== undefined && named !== "neutral",
    fill: SVG_INK[named ?? "neutral"]!,
  };
};

/** A colour thinned to a share: what a drawing sets behind its point. */
const thin = (color: string, pct: number) =>
  `color-mix(in srgb, ${color} ${pct}%, transparent)`;

/** The one quiet line over a figure or a drawing: small, spaced capitals. */
const LABEL = "text-micro font-medium tracking-wide text-tertiary uppercase";

/** Series inks: the ink first, then the accent, then the ink fainter. */
const SERIES_INK = ["var(--color-text-primary)", "var(--dv-accent)", ink(40), ink(20)];

/** One hue from full to faint: series or shares that are told apart by depth. */
const hueInks = (fill: string) => [
  fill,
  thin(fill, 55),
  thin(fill, 32),
  thin(fill, 18),
];

function formatObservedAt(
  iso: string | undefined,
  locale: string,
  timeZone?: string
): string | undefined {
  if (!iso) return undefined;
  const ms = Date.parse(iso);
  if (!Number.isFinite(ms)) return undefined;
  try {
    return new Intl.DateTimeFormat(locale || undefined, {
      timeZone: timeZone || undefined,
      month: "short",
      day: "numeric",
      hour: "2-digit",
      minute: "2-digit",
    }).format(ms);
  } catch {
    return undefined;
  }
}

function parseSavedState(
  raw: string | null | undefined
): Record<string, unknown> | undefined {
  if (!raw) return undefined;
  try {
    const parsed = JSON.parse(raw);
    return parsed && typeof parsed === "object" && !Array.isArray(parsed)
      ? (parsed as Record<string, unknown>)
      : undefined;
  } catch {
    return undefined;
  }
}

function toViewState(state: CirState): ViewState {
  const out: ViewState = {};
  for (const [k, v] of Object.entries(state)) {
    if (
      v === null ||
      typeof v === "boolean" ||
      typeof v === "string" ||
      (typeof v === "number" && Number.isFinite(v))
    ) {
      out[k] = v;
    }
  }
  return out;
}

const MAX_METRIC_SLOTS = 256;

const MetricRoll = createContext<{
  readonly trigger: number;
  readonly isRefresh: boolean;
  readonly slots: Map<string, RollingSlotEntry>;
  readonly resolveSlot: (label: string, path: string) => string;
} | null>(null);

export const DeclarativeUiView = memo(function DeclarativeUiView({
  payload,
  savedStateJson,
  size = "chat",
  locale,
  timeZone,
  onSaveState,
  onRequest,
  onOpenLink,
  onExpand,
  onRefresh,
  refreshing = false,
  themed = false,
  onError,
}: Props) {
  const tile = isTileSize(size);
  const cir = useMemo(() => normalizeToCir(payload), [payload]);
  const validation = useMemo(
    () =>
      cir
        ? validateCirPayload(cir)
        : ({ ok: false, reason: "Invalid UI payload" } as const),
    [cir]
  );
  const onErrorRef = useRef(onError);
  onErrorRef.current = onError;
  const onSaveRef = useRef(onSaveState);
  onSaveRef.current = onSaveState;

  useEffect(() => {
    if (!validation.ok) onErrorRef.current(validation.reason);
  }, [validation]);

  const nowMs = useCirClock(cir?.clock, payload);

  const [savedOverrides, setSavedOverrides] = useState<Record<string, unknown>>(
    () => parseSavedState(savedStateJson) ?? {}
  );
  const [localOverrides, setLocalOverrides] = useState<CirState>({});
  const state = useMemo<CirState>(
    () => (cir ? { ...initCirState(cir, savedOverrides), ...localOverrides } : {}),
    [cir, savedOverrides, localOverrides]
  );
  const stateRef = useRef<CirState>(state);
  stateRef.current = state;
  const cirRef = useRef(cir);
  cirRef.current = cir;

  const sent = useRef<string[]>([]);
  const settle = useRef<CancelUiTimer | undefined>(undefined);

  const flush = useCallback(() => {
    settle.current?.();
    settle.current = undefined;
    const currentCir = cirRef.current;
    const toPersist = currentCir
      ? persistableCirState(currentCir, stateRef.current)
      : stateRef.current;
    const text = JSON.stringify(toPersist);
    sent.current = [...sent.current.slice(-15), text];
    onSaveRef.current(toPersist as unknown as ViewState);
  }, []);

  useEffect(() => {
    if (!savedStateJson) return;
    const own = sent.current.indexOf(savedStateJson);
    if (own >= 0) {
      sent.current = sent.current.slice(own + 1);
      return;
    }
    const currentCir = cirRef.current;
    const currentPersistable = currentCir
      ? persistableCirState(currentCir, stateRef.current)
      : stateRef.current;
    if (savedStateJson === JSON.stringify(currentPersistable)) return;
    const restored = parseSavedState(savedStateJson);
    if (!restored) return;
    setSavedOverrides((prev) => ({ ...prev, ...restored }));
    setLocalOverrides((prev) => {
      const next = { ...prev };
      for (const k of Object.keys(restored)) delete next[k];
      return next;
    });
  }, [savedStateJson]);

  useEffect(() => () => (settle.current ? flush() : undefined), [flush]);

  const updateState = useCallback(
    (updater: (prev: CirState) => CirState) => {
      const prev = stateRef.current;
      const next = updater(prev);
      if (next === prev) return;
      stateRef.current = next;
      setLocalOverrides((prevLocal) => ({ ...prevLocal, ...next }));
      settle.current?.();
      settle.current = uiClock.after(SAVE_SETTLE_MS, flush);
    },
    [flush]
  );

  const [localUi, setLocalUi] = useState<Record<string, string | boolean>>({});
  const onSetLocalUi = useCallback((path: string, val: string | boolean) => {
    setLocalUi((prev) => (prev[path] === val ? prev : { ...prev, [path]: val }));
  }, []);

  const prevPayloadRef = useRef(payload);
  const payloadRevRef = useRef(0);
  if (payload !== prevPayloadRef.current) {
    prevPayloadRef.current = payload;
    payloadRevRef.current += 1;
  }
  const committedPayloadRevRef = useRef(0);
  const metricSlotsRef = useRef<Map<string, RollingSlotEntry> | null>(null);
  if (metricSlotsRef.current === null) {
    metricSlotsRef.current = new Map();
  }
  const payloadRev = payloadRevRef.current;
  const isRefresh = payloadRev !== committedPayloadRevRef.current;

  useEffect(() => {
    committedPayloadRevRef.current = payloadRev;
    const slots = metricSlotsRef.current;
    if (!slots) return;
    for (const [key, entry] of slots) {
      if (entry.rev < payloadRev) {
        slots.delete(key);
      }
    }
    if (slots.size > MAX_METRIC_SLOTS) {
      const excess = slots.size - MAX_METRIC_SLOTS;
      let dropped = 0;
      for (const key of slots.keys()) {
        slots.delete(key);
        dropped += 1;
        if (dropped >= excess) break;
      }
    }
  }, [payloadRev]);

  const metricRoll = useMemo(() => {
    const assigned = new Map<string, string>();
    const counts = new Map<string, number>();
    return {
      trigger: payloadRev,
      isRefresh,
      slots: metricSlotsRef.current!,
      resolveSlot(label: string, path: string): string {
        const cacheKey = `${path}\0${label}`;
        const hit = assigned.get(cacheKey);
        if (hit !== undefined) return hit;
        const nth = counts.get(label) ?? 0;
        counts.set(label, nth + 1);
        const key = `metric:${label}:${nth}`;
        assigned.set(cacheKey, key);
        return key;
      },
    };
  }, [payloadRev, isRefresh]);

  const legacyMediumAsSmall = useMemo(
    () => size === "medium" && Boolean(cir && !cirHasExplicitMedium(cir)),
    [size, cir]
  );

  const env: CirEnv = useMemo(
    () => ({ size, now: nowMs, state, legacyMediumAsSmall }),
    [size, nowMs, state, legacyMediumAsSmall]
  );

  const visibleBudget = useMemo(
    () =>
      cir && validation.ok
        ? computeCirVisibleBudget(cir, env, localUi)
        : EMPTY_VISIBLE_BUDGET,
    [cir, validation.ok, env, localUi]
  );

  const [fontRev, setFontRev] = useState(0);
  const sawUnloadedFontsRef = useRef(false);
  if (
    typeof document !== "undefined" &&
    document.fonts &&
    document.fonts.status !== "loaded"
  ) {
    sawUnloadedFontsRef.current = true;
  }
  useEffect(() => {
    if (typeof document === "undefined" || !document.fonts) return;
    let alive = true;
    const bump = () => {
      if (!alive) return;
      sawUnloadedFontsRef.current = false;
      invalidateLeadWidthCache();
      setFontRev((r) => r + 1);
    };
    if (document.fonts.status !== "loaded") {
      void document.fonts.ready.then(bump);
    } else if (sawUnloadedFontsRef.current) {
      bump();
    }
    document.fonts.addEventListener?.("loadingdone", bump);
    return () => {
      alive = false;
      document.fonts.removeEventListener?.("loadingdone", bump);
    };
  }, []);

  const rootLeadWidth = useMemo(() => {
    void fontRev;
    if (!cir || !validation.ok) return null;
    const rootNode = cir.nodes[cir.root];
    if (!rootNode || rootNode.type === "Surface") return null;
    return computeCirScopeLeadWidth(
      cir,
      rootNode,
      "0",
      env,
      localUi,
      VIEW_ROOM[size],
      true
    );
  }, [cir, validation.ok, env, localUi, size, fontRev]);

  if (!cir || !validation.ok) return null;

  return (
    <div
      className={cx(
        "comma-declarative-ui w-full min-w-0 text-sm text-secondary tabular-nums",
        size === "chat" && "max-w-[440px]",
        tile && "flex min-h-0 flex-1 flex-col",
        themed ? THEMED_ACCENT : ACCENT
      )}
      data-testid="declarative-ui-view"
      data-size={size}
    >
      <Themed.Provider value={themed}>
        <Compact.Provider value={tile}>
          <Room.Provider value={VIEW_ROOM[size]}>
            <LeadFontRev.Provider value={fontRev}>
              <LeadRail.Provider value={rootLeadWidth}>
                <MetricRoll.Provider value={metricRoll}>
                  <CirErrorBoundary
                    summary={cir.summary}
                    resetKey={payload}
                    onError={onError}
                  >
                    <RenderCirNode
                      cir={cir}
                      nodeIdx={cir.root}
                      nodePath="0"
                      env={env}
                      locale={locale}
                      timeZone={timeZone}
                      onUpdateState={updateState}
                      onRequest={onRequest}
                      onOpenLink={onOpenLink}
                      onExpand={onExpand}
                      onRefresh={onRefresh}
                      refreshing={refreshing}
                      visibleBudget={visibleBudget}
                      localUi={localUi}
                      onSetLocalUi={onSetLocalUi}
                    />
                    {cir.streaming ? <CirStreamingTail /> : null}
                  </CirErrorBoundary>
                </MetricRoll.Provider>
              </LeadRail.Provider>
            </LeadFontRev.Provider>
          </Room.Provider>
        </Compact.Provider>
      </Themed.Provider>
    </div>
  );
});

const EMPTY_VISIBLE_BUDGET = new Set<string>();

function computeCirVisibleBudget(
  cir: CirPayload,
  rootEnv: CirEnv,
  localUi: Record<string, string | boolean>
): Set<string> {
  const allowed = new Set<string>();
  let count = 0;

  const walkChildren = (node: CirNode, env: CirEnv, path: string) => {
    if (node.each) {
      const listVal = evalCirExpr(cir, node.each.listExpr, env).value;
      if (!Array.isArray(listVal)) return;
      const lim = Math.min(listVal.length, CIR_MAX_LIST_ITEMS);
      const tplIdx = node.each.templateNode;
      for (let i = 0; i < lim; i++) {
        if (count >= CIR_MAX_RENDERED_NODES) return;
        walk(tplIdx, { ...env, item: listVal[i]!, index: i }, `${path}#${i}`);
      }
      return;
    }
    const kids = node.children ?? [];
    for (let i = 0; i < kids.length; i++) {
      if (count >= CIR_MAX_RENDERED_NODES) return;
      walk(kids[i]!, env, `${path}.${i}`);
    }
  };

  const walk = (nodeIdx: number, env: CirEnv, path: string) => {
    if (count >= CIR_MAX_RENDERED_NODES) return;
    const node = cir.nodes[nodeIdx];
    if (!node || !cirWhen(cir, env, node)) return;
    count += 1;
    allowed.add(path);
    const p = node.props ?? {};

    if (node.type === "Match") {
      const target = resolveMatchCase(node.cases, env.size);
      if (target === undefined) return;
      const list = Array.isArray(target) ? target : [target];
      for (let i = 0; i < list.length; i++) {
        walk(list[i]!, env, `${path}.m${i}`);
      }
      return;
    }

    if (node.type === "Tabs") {
      const tabNodes = (node.children ?? [])
        .map((idx, origIdx) => ({ idx, origIdx, tab: cir.nodes[idx] }))
        .filter((e): e is { idx: number; origIdx: number; tab: CirNode } =>
          Boolean(e.tab && e.tab.type === "Tab" && cirWhen(cir, env, e.tab))
        );
      const firstId = tabNodes[0]
        ? cirTabIdOf(tabNodes[0].tab, tabNodes[0].origIdx)
        : "";
      const defaultId =
        typeof p.active === "string" &&
        tabNodes.some((e) => cirTabIdOf(e.tab, e.origIdx) === p.active)
          ? p.active
          : firstId;
      const bind = typeof p.bind === "string" ? p.bind : undefined;
      const boundRaw = bind ? env.state[bind] : undefined;
      const bound = typeof boundRaw === "string" ? boundRaw : undefined;
      const localVal = localUi[path];
      const localActive = typeof localVal === "string" ? localVal : defaultId;
      const activeId =
        bound && tabNodes.some((e) => cirTabIdOf(e.tab, e.origIdx) === bound)
          ? bound
          : localActive;
      const activeEntry =
        tabNodes.find((e) => cirTabIdOf(e.tab, e.origIdx) === activeId) ?? tabNodes[0];
      if (activeEntry) {
        walkChildren(activeEntry.tab, env, `${path}.t${activeEntry.origIdx}`);
      }
      return;
    }

    if (node.type === "Collapse") {
      const bind = typeof p.bind === "string" ? p.bind : undefined;
      const bound = bind ? env.state[bind] : undefined;
      const localVal = localUi[path];
      const localOpen = typeof localVal === "boolean" ? localVal : Boolean(p.open);
      const open = bound !== undefined ? cirToBool(bound) : localOpen;
      if (open) {
        walkChildren(node, env, path);
      }
      return;
    }

    if (node.type === "Diff" && (p.mode === "split" || p.mode === "swipe")) {
      const kids = node.children ?? [];
      if (kids[0] !== undefined) walk(kids[0], env, `${path}.d0`);
      if (kids[1] !== undefined) walk(kids[1], env, `${path}.d1`);
      return;
    }

    if (
      node.type === "Surface" &&
      !node.each &&
      (env.size === "small" || env.size === "medium" || env.size === "large")
    ) {
      const entries = resolveSurfaceTileEntries(cir, node, path, env);
      if (
        env.size === "small" ||
        (env.size === "medium" && matchMediumMetricVisual(cir, entries, env) !== null)
      ) {
        for (const entry of entries) {
          walk(entry.idx, env, entry.path);
        }
        return;
      }
      if (entries.some((entry) => entry.path.includes(".s"))) {
        const beforeCount = count;
        walkChildren(node, env, path);
        const afterCount = count;
        count = beforeCount;
        for (const entry of entries) {
          walk(entry.idx, env, entry.path);
        }
        count = Math.max(afterCount, count);
        return;
      }
    }

    walkChildren(node, env, path);
  };

  walk(cir.root, rootEnv, "0");
  return allowed;
}

type CirNodeProps = {
  cir: CirPayload;
  nodeIdx: number;
  nodePath: string;
  env: CirEnv;
  locale: string;
  timeZone?: string | undefined;
  onUpdateState: (updater: (prev: CirState) => CirState) => void;
  /** `asker` tells the control that asked from the view's others. */
  onRequest: (proposal: string, asker: string) => void;
  onOpenLink: (url: string) => void;
  onExpand?: (() => void) | undefined;
  onRefresh?: (() => void) | undefined;
  refreshing?: boolean | undefined;
  visibleBudget: Set<string>;
  localUi: Record<string, string | boolean>;
  onSetLocalUi: (path: string, val: string | boolean) => void;
};

function isExprBox(v: unknown): v is { $expr: CirExprRef } {
  return (
    typeof v === "object" &&
    v !== null &&
    !Array.isArray(v) &&
    Object.prototype.hasOwnProperty.call(v, "$expr")
  );
}

function cirRawVal(cir: CirPayload, env: CirEnv, raw: unknown): CirValue {
  if (isExprBox(raw)) {
    return evalCirExpr(cir, raw.$expr, env).value;
  }
  if (raw === undefined) return null;
  return raw as CirValue;
}

function cirPeople(cir: CirPayload, env: CirEnv, raw: unknown): ViewPerson[] {
  const val = cirRawVal(cir, env, raw);
  if (!Array.isArray(val)) return [];
  const out: ViewPerson[] = [];
  for (const entry of val) {
    const resolved = isExprBox(entry)
      ? evalCirExpr(cir, entry.$expr, env).value
      : entry;
    if (typeof resolved === "string") {
      const trimmed = resolved.trim();
      if (trimmed) out.push(trimmed);
    } else if (resolved && typeof resolved === "object" && !Array.isArray(resolved)) {
      const rec = resolved as Record<string, unknown>;
      const name = cirStr(cir, env, rec.name).trim();
      const src = rec.src !== undefined ? cirStr(cir, env, rec.src).trim() : "";
      if (name || src) {
        out.push({ name: name || "?", ...(src ? { src } : {}) });
      }
    }
  }
  return out;
}

function cirOptStr(cir: CirPayload, env: CirEnv, raw: unknown): string | undefined {
  if (raw === undefined || raw === null) return undefined;
  const v = cirStr(cir, env, raw);
  return v !== "" ? v : undefined;
}

function cirVal(cir: CirPayload, env: CirEnv, raw: unknown): CirValue {
  if (isExprBox(raw)) {
    return evalCirExpr(cir, raw.$expr, env).value;
  }
  if (
    raw === null ||
    typeof raw === "boolean" ||
    typeof raw === "number" ||
    typeof raw === "string"
  ) {
    return raw;
  }
  return null;
}

function cirStr(cir: CirPayload, env: CirEnv, raw: unknown): string {
  if (raw === undefined || raw === null) return "";
  if (isExprBox(raw)) return cirToStr(evalCirExpr(cir, raw.$expr, env).value);
  return cirToStr(raw as CirValue);
}

function cirNum(cir: CirPayload, env: CirEnv, raw: unknown, fallback = 0): number {
  if (raw === undefined || raw === null) return fallback;
  if (isExprBox(raw)) return cirToNum(evalCirExpr(cir, raw.$expr, env).value);
  if (typeof raw === "number" && Number.isFinite(raw)) return raw;
  return cirToNum(raw as CirValue);
}

function cirWhen(cir: CirPayload, env: CirEnv, node: CirNode): boolean {
  if (node.when === undefined) return true;
  return cirToBool(evalCirExpr(cir, node.when, env).value);
}

function cirShowsHandler(
  cir: CirPayload,
  handlerIdx: number | undefined,
  size: ViewSize,
  onExpand: (() => void) | undefined,
  onRefresh: (() => void) | undefined
): boolean {
  if (handlerIdx === undefined) return false;
  const ops = cir.handlers[handlerIdx];
  if (!ops || ops.length === 0) return false;
  const canExpand = isTileSize(size) && Boolean(onExpand);
  const canRefresh = Boolean(onRefresh);
  return ops.some((op) => {
    if (op[0] === "expand") return canExpand;
    if (op[0] === "refresh") return canRefresh;
    return true;
  });
}

function cirHasRefreshOp(cir: CirPayload, handlerIdx: number | undefined): boolean {
  if (handlerIdx === undefined) return false;
  const ops = cir.handlers[handlerIdx];
  if (!ops || ops.length === 0) return false;
  return ops.some((op) => op[0] === "refresh");
}

function invokeCirHandler(
  handlerIdx: number | undefined,
  props: CirNodeProps,
  eventValue?: CirValue
): Promise<boolean> | boolean {
  if (handlerIdx === undefined) return false;
  const { cir, env, onUpdateState, onRequest, onOpenLink, onExpand, onRefresh } = props;
  let copiedText: string | undefined;
  let reqText: string | undefined;
  let openUrlStr: string | undefined;
  let shouldExpand = false;
  let shouldRefresh = false;

  onUpdateState((prev) => {
    const runEnv: CirEnv = {
      ...env,
      state: prev,
      ...(eventValue !== undefined ? { eventValue } : {}),
    };
    const outcome = runCirHandler(cir, handlerIdx, runEnv);
    copiedText = outcome.copied;
    reqText = outcome.request;
    openUrlStr = outcome.openUrl;
    shouldExpand = Boolean(outcome.expand);
    shouldRefresh = Boolean(outcome.refresh);
    return outcome.stateChanged ? outcome.nextState : prev;
  });

  if (reqText) onRequest(reqText, `${handlerIdx}:${env.index ?? ""}`);
  if (openUrlStr) onOpenLink(openUrlStr);
  if (shouldExpand && isTileSize(env.size)) onExpand?.();
  if (shouldRefresh) onRefresh?.();
  if (copiedText) {
    const clip = navigator.clipboard;
    if (clip && typeof clip.writeText === "function") {
      return clip.writeText(copiedText).then(
        () => true,
        () => false
      );
    }
    return false;
  }
  return false;
}

/**
 * Atomically updates a bound state slot and runs `onChange` against the post-bind state,
 * preventing stale-state overwrites and enforcing `isValidCirStateKey`.
 */
function applyBindAndChange(
  bindKey: string,
  nextVal: CirValue | ((prev: CirState) => CirValue),
  handlerIdx: number | undefined,
  props: CirNodeProps
) {
  const { cir, env, onUpdateState, onRequest, onOpenLink, onExpand, onRefresh } = props;
  const validKey = bindKey && isValidCirStateKey(bindKey) ? bindKey : "";
  if (!validKey && handlerIdx === undefined) return;
  let copiedText: string | undefined;
  let reqText: string | undefined;
  let openUrlStr: string | undefined;
  let shouldExpand = false;
  let shouldRefresh = false;

  onUpdateState((prev) => {
    const resolved = typeof nextVal === "function" ? nextVal(prev) : nextVal;
    let afterBind = prev;
    if (validKey) {
      const cand = { ...prev, [validKey]: resolved };
      if (isCirStateWithinBudget(cand)) {
        afterBind = cand;
      }
    }
    if (handlerIdx === undefined) return afterBind;
    const outcome = runCirHandler(cir, handlerIdx, {
      ...env,
      state: afterBind,
      eventValue: resolved,
    });
    copiedText = outcome.copied;
    reqText = outcome.request;
    openUrlStr = outcome.openUrl;
    shouldExpand = Boolean(outcome.expand);
    shouldRefresh = Boolean(outcome.refresh);
    return outcome.stateChanged ? outcome.nextState : afterBind;
  });

  if (reqText) onRequest(reqText, `${handlerIdx}:${env.index ?? ""}`);
  if (openUrlStr) onOpenLink(openUrlStr);
  if (shouldExpand && isTileSize(env.size)) onExpand?.();
  if (shouldRefresh) onRefresh?.();
  if (copiedText) {
    const clip = navigator.clipboard;
    if (clip && typeof clip.writeText === "function") {
      void clip.writeText(copiedText).catch(() => {});
    }
  }
}

function CirChildren({
  cir,
  node,
  nodePath,
  env,
  locale,
  timeZone,
  onUpdateState,
  onRequest,
  onOpenLink,
  onExpand,
  onRefresh,
  refreshing,
  visibleBudget,
  localUi,
  onSetLocalUi,
}: Omit<CirNodeProps, "nodeIdx"> & { node: CirNode }) {
  if (node.each) {
    const listVal = evalCirExpr(cir, node.each.listExpr, env).value;
    if (!Array.isArray(listVal)) return null;
    const lim = Math.min(listVal.length, CIR_MAX_LIST_ITEMS);
    const tplIdx = node.each.templateNode;
    return (
      <>
        {listVal.slice(0, lim).map((item, idx) => (
          <RenderCirNode
            key={idx}
            cir={cir}
            nodeIdx={tplIdx}
            nodePath={`${nodePath}#${idx}`}
            env={{ ...env, item, index: idx }}
            locale={locale}
            timeZone={timeZone}
            onUpdateState={onUpdateState}
            onRequest={onRequest}
            onOpenLink={onOpenLink}
            onExpand={onExpand}
            onRefresh={onRefresh}
            refreshing={refreshing}
            visibleBudget={visibleBudget}
            localUi={localUi}
            onSetLocalUi={onSetLocalUi}
          />
        ))}
      </>
    );
  }
  const kids = node.children ?? [];
  return (
    <>
      {kids.map((childIdx, i) => (
        <RenderCirNode
          key={`${childIdx}-${i}`}
          cir={cir}
          nodeIdx={childIdx}
          nodePath={`${nodePath}.${i}`}
          env={env}
          locale={locale}
          timeZone={timeZone}
          onUpdateState={onUpdateState}
          onRequest={onRequest}
          onOpenLink={onOpenLink}
          onExpand={onExpand}
          onRefresh={onRefresh}
          refreshing={refreshing}
          visibleBudget={visibleBudget}
          localUi={localUi}
          onSetLocalUi={onSetLocalUi}
        />
      ))}
    </>
  );
}

const CIR_TREE_MAX_DEPTH = 20;

function cirHoldsList(
  cir: CirPayload,
  nodeIdx: number,
  env: CirEnv,
  depth = 0
): boolean {
  if (depth > CIR_TREE_MAX_DEPTH) return false;
  const node = cir.nodes[nodeIdx];
  if (!node || !cirWhen(cir, env, node)) return false;
  if (node.type === "Match") {
    const target = resolveMatchCase(node.cases, env.size);
    if (target === undefined) return false;
    const list = Array.isArray(target) ? target : [target];
    return list.some((idx) => cirHoldsList(cir, idx, env, depth + 1));
  }
  if (node.type === "List") {
    if (node.each) {
      const v = evalCirExpr(cir, node.each.listExpr, env).value;
      return Array.isArray(v) && v.length >= 1;
    }
    if (Array.isArray(node.props?.items)) {
      return (node.props.items as unknown[]).length >= 1;
    }
    const visible = (node.children ?? []).filter((idx) => {
      const child = cir.nodes[idx];
      return child && cirWhen(cir, env, child);
    });
    return visible.length >= 1;
  }
  if (node.type === "Table" && isTileSize(env.size)) {
    const rows = Array.isArray(node.props?.rows) ? node.props.rows.length : 0;
    return env.size === "large" ? rows > 1 : rows > 0;
  }
  if (node.type === "Tabs") {
    return (node.children ?? []).some((idx) => {
      const tab = cir.nodes[idx];
      return Boolean(
        tab &&
        (tab.children ?? []).some((cIdx) => cirHoldsList(cir, cIdx, env, depth + 1))
      );
    });
  }
  if (node.type === "Inset" || node.type === "Stack") {
    return (node.children ?? []).some((idx) => cirHoldsList(cir, idx, env, depth + 1));
  }
  return false;
}

/**
 * Whether a part takes the height a `large` tile has left: a plot or a picture
 * does, and what holds one hands it on, so the room goes into the drawing and
 * not between the parts. Pion: `duv_fills`.
 */
function cirFills(cir: CirPayload, nodeIdx: number, env: CirEnv, depth = 0): boolean {
  if (depth > CIR_TREE_MAX_DEPTH) return false;
  const node = cir.nodes[nodeIdx];
  if (env.size !== "large" || !node || !cirWhen(cir, env, node)) return false;
  if (node.type === "Match") {
    const target = resolveMatchCase(node.cases, env.size);
    if (target === undefined) return false;
    const list = Array.isArray(target) ? target : [target];
    return list.some((idx) => cirFills(cir, idx, env, depth + 1));
  }
  if (node.type === "Chart") return node.props?.chart !== "dots";
  if (node.type === "Media") return true;
  if (node.type === "Tabs" || node.type === "Tab" || node.type === "Stack")
    return (node.children ?? []).some((idx) => cirFills(cir, idx, env, depth + 1));
  return false;
}

/**
 * Whether rows come first in what stands under a head: each brings room of its
 * own over its words, so the head stands that much closer. Pion: `duv_rows_first`.
 */
function cirRowsFirst(cir: CirPayload, kids: readonly number[], env: CirEnv): boolean {
  const first = kids
    .map((idx) => cir.nodes[idx])
    .find((child) => child && cirWhen(cir, env, child));
  return first?.type === "List" || first?.type === "Item";
}

const textIdentity = (val: string) => val;

function RenderCirNode(props: CirNodeProps) {
  const { cir, nodeIdx, nodePath, env, locale, timeZone, onOpenLink, visibleBudget } =
    props;
  const metricRoll = useContext(MetricRoll);
  if (!visibleBudget.has(nodePath)) return null;
  const node = cir.nodes[nodeIdx];
  if (!node || !cirWhen(cir, env, node)) return null;
  const p = node.props ?? {};
  const s = (raw: unknown) => cirStr(cir, env, raw);
  const n = (raw: unknown, fb = 0) => cirNum(cir, env, raw, fb);
  const viewState = toViewState(env.state);

  switch (node.type) {
    case "Match": {
      const target = resolveMatchCase(node.cases, env.size);
      if (target === undefined) return null;
      const list = Array.isArray(target) ? target : [target];
      return (
        <>
          {list.map((idx, i) => (
            <RenderCirNode
              key={`${idx}-${i}`}
              {...props}
              nodeIdx={idx}
              nodePath={`${nodePath}.m${i}`}
            />
          ))}
        </>
      );
    }

    case "Stack":
      return <CirStack {...props} node={node} />;

    case "Row": {
      const gap = typeof p.gap === "string" ? p.gap : "md";
      const align = typeof p.align === "string" ? p.align : "center";
      const justify = typeof p.justify === "string" ? p.justify : undefined;
      return (
        <CirRowScope {...props} node={node} gap={gap} align={align} justify={justify} />
      );
    }

    case "Grid":
      return <CirGrid {...props} node={node} />;

    case "Surface":
      return <CirSurface {...props} node={node} />;

    case "Inset":
      return <CirInset {...props} node={node} />;

    case "List":
      return <CirList {...props} node={node} />;

    case "Item":
      return <CirStandaloneItem {...props} />;

    case "Divider":
      return <hr className={cx("m-0 border-0 border-t-[0.5px]", RULE)} />;

    case "Text": {
      const roleName = typeof p.role === "string" ? p.role : "body";
      const role =
        roleName === "title"
          ? "text-md font-semibold text-primary"
          : roleName === "heading"
            ? "text-sm font-semibold text-primary"
            : roleName === "label"
              ? LABEL
              : roleName === "caption"
                ? "text-xs text-tertiary"
                : roleName === "mono"
                  ? "font-mono text-xs text-secondary"
                  : "text-sm text-secondary";
      const lines = textLines(
        typeof p.lines === "number" ? p.lines : undefined,
        env.size
      );
      const words = s(p.text);
      const tone = normalizeViewTone(cirRawVal(cir, env, p.tone));
      const emphasis = Array.isArray(p.emphasis)
        ? p.emphasis.map((e) => s(e))
        : undefined;
      return (
        <p
          className={cx(
            "m-0 shrink-0 whitespace-pre-wrap break-words",
            lines ? CLAMP[lines] : undefined,
            role,
            p.bold === true && "font-semibold text-primary",
            tone && tone !== "neutral" && TONE_TEXT[tone],
            p.muted === true && "text-tertiary"
          )}
        >
          {emphasis
            ? emphasisRuns(words, emphasis).map((run, idx) =>
                run.strong ? (
                  <strong key={idx} className="font-medium text-primary">
                    {run.text}
                  </strong>
                ) : (
                  run.text
                )
              )
            : words}
        </p>
      );
    }

    case "Metric": {
      const rawVal = cirVal(cir, env, p.value);
      const metricNode: Extract<ViewNode, { type: "metric" }> = {
        type: "metric",
        ...(p.label !== undefined ? { label: s(p.label) } : {}),
        value: typeof rawVal === "number" ? rawVal : cirToStr(rawVal),
        ...(p.unit !== undefined ? { unit: s(p.unit) } : {}),
        ...(p.delta && typeof p.delta === "object"
          ? {
              delta: {
                ...(p.delta as { direction?: "up" | "down" | "flat"; good?: boolean }),
                value: s((p.delta as { value?: unknown }).value),
              },
            }
          : {}),
        ...(p.caption !== undefined ? { caption: s(p.caption) } : {}),
      };
      const metricLabel = metricNode.label ?? "";
      const semanticSlot = metricRoll
        ? metricRoll.resolveSlot(metricLabel, nodePath)
        : undefined;
      return (
        <DeclarativeMetric
          key={semanticSlot}
          node={metricNode}
          text={textIdentity}
          size={env.size}
          slotKey={semanticSlot}
        />
      );
    }

    case "Badge": {
      const bTone = normalizeViewTone(cirRawVal(cir, env, p.tone));
      const bStatus = normalizeViewStatus(cirRawVal(cir, env, p.status));
      return (
        <StatusBadge
          part={{
            ...(bTone ? { tone: bTone } : {}),
            ...(bStatus ? { status: bStatus } : {}),
          }}
          className="self-start"
        >
          {s(p.label ?? p.text)}
        </StatusBadge>
      );
    }

    case "Progress": {
      const segments = Array.isArray(p.segments)
        ? (p.segments as Array<Record<string, unknown>>).map((seg) => ({
            label: s(seg?.label),
            value: n(seg?.value, 0),
            ...(seg?.valueText !== undefined ? { valueText: s(seg.valueText) } : {}),
            ...(seg?.tone ? { tone: seg.tone as ViewTone } : {}),
          }))
        : undefined;
      const pTone = normalizeViewTone(cirRawVal(cir, env, p.tone));
      const progressNode: Extract<ViewNode, { type: "progress" }> = {
        type: "progress",
        ...(p.label !== undefined ? { label: s(p.label) } : {}),
        ...(p.value !== undefined ? { value: n(p.value, 0) } : {}),
        ...(typeof p.max === "number" ? { max: p.max } : {}),
        ...(p.valueText !== undefined ? { valueText: s(p.valueText) } : {}),
        ...(pTone ? { tone: pTone } : {}),
        ...(typeof p.steps === "number" ? { steps: p.steps } : {}),
        ...(segments ? { segments } : {}),
      };
      return (
        <DeclarativeProgress
          node={progressNode}
          state={viewState}
          size={env.size}
          text={textIdentity}
        />
      );
    }

    case "Gauge": {
      const gTone = normalizeViewTone(cirRawVal(cir, env, p.tone));
      const gaugeNode: Extract<ViewNode, { type: "gauge" }> = {
        type: "gauge",
        value: n(p.value, 0),
        ...(typeof p.min === "number" ? { min: p.min } : {}),
        ...(typeof p.max === "number" ? { max: p.max } : {}),
        ...(p.valueText !== undefined ? { valueText: s(p.valueText) } : {}),
        ...(p.label !== undefined ? { label: s(p.label) } : {}),
        ...(Array.isArray(p.ends) ? { ends: p.ends.map((e) => s(e)) } : {}),
        ...(p.style === "arc" || p.style === "ring" ? { style: p.style } : {}),
        ...(gTone ? { tone: gTone } : {}),
      };
      return (
        <DeclarativeGauge
          node={gaugeNode}
          state={viewState}
          size={env.size}
          text={textIdentity}
        />
      );
    }

    case "Kv": {
      const items = (Array.isArray(p.items) ? p.items : []) as Array<{
        label: unknown;
        value: unknown;
        mono?: boolean;
        tone?: ViewTone;
        badge?: unknown;
      }>;
      const resolvedItems: Extract<ViewNode, { type: "kv" }>["items"] = items.map(
        (it) => {
          const val = cirVal(cir, env, it.value);
          return {
            label: s(it.label),
            value: typeof val === "number" ? val : cirToStr(val),
            ...(it.mono !== undefined ? { mono: it.mono } : {}),
            ...(it.tone !== undefined ? { tone: it.tone } : {}),
            ...(it.badge !== undefined ? { badge: s(it.badge) } : {}),
          };
        }
      );
      const tile = isTileSize(env.size);
      const stacked = !tile && stacksValues(resolvedItems);
      return (
        <dl className="m-0 flex min-w-0 shrink-0 flex-col">
          {resolvedItems.map((item, idx) => (
            <div
              key={idx}
              className={cx(
                stacked
                  ? "flex flex-col gap-xxs"
                  : "flex items-baseline justify-between gap-lg",
                tile ? "py-xs" : "py-md",
                idx > 0 && cx("border-t-[0.5px]", RULE),
                idx === 0 && "pt-xs",
                idx === resolvedItems.length - 1 && "pb-xs"
              )}
            >
              <dt
                className={cx(
                  "min-w-0 text-tertiary",
                  stacked ? "text-xs" : "text-sm",
                  tile && "truncate"
                )}
              >
                {item.label}
              </dt>
              <dd
                className={cx(
                  "m-0 flex min-w-0 items-center gap-sm",
                  !stacked && "text-right",
                  tile && "max-w-[70%] shrink-0"
                )}
              >
                <span
                  className={cx(
                    "text-sm tabular-nums",
                    !stacked && "font-medium",
                    tile && "truncate",
                    item.mono && "font-mono text-xs",
                    item.tone && item.tone !== "neutral"
                      ? TONE_TEXT[item.tone]
                      : "text-primary"
                  )}
                >
                  {typeof item.value === "number"
                    ? formatFiniteNumber(item.value)
                    : item.value}
                </span>
                {item.badge ? (
                  <Badge color={TONE_BADGE[item.tone ?? "neutral"]} size="sm">
                    {item.badge}
                  </Badge>
                ) : null}
              </dd>
            </div>
          ))}
        </dl>
      );
    }

    case "Table": {
      const rawRows = Array.isArray(p.rows) ? p.rows : [];
      const rows: ViewTableCell[][] = rawRows
        .filter((r): r is unknown[] => Array.isArray(r))
        .map((r) =>
          r.map((cell): ViewTableCell => {
            if (cell === null || cell === undefined) return null;
            if (isExprBox(cell)) {
              const v = cirVal(cir, env, cell);
              if (v === null || v === undefined) return null;
              if (typeof v === "boolean") return v;
              return typeof v === "number" ? v : cirToStr(v);
            }
            if (cell && typeof cell === "object" && !Array.isArray(cell)) {
              const c = cell as Record<string, unknown>;
              return {
                text: s(c.text),
                ...(c.mono !== undefined ? { mono: Boolean(c.mono) } : {}),
                ...(c.tone ? { tone: c.tone as ViewTone } : {}),
                ...(c.badge !== undefined ? { badge: s(c.badge) } : {}),
              };
            }
            if (typeof cell === "boolean") return cell;
            if (typeof cell === "number" && Number.isFinite(cell)) return cell;
            return s(cell);
          })
        );
      const tableNode: Extract<ViewNode, { type: "table" }> = {
        type: "table",
        columns: Array.isArray(p.columns) ? p.columns.map((c) => s(c)) : [],
        rows,
        ...(Array.isArray(p.align)
          ? { align: p.align as Array<"left" | "center" | "right"> }
          : {}),
      };
      const pageKey = `${props.nodePath}.page`;
      const rawPage = Number(props.localUi[pageKey] ?? "0");
      const currentPage =
        Number.isFinite(rawPage) && rawPage >= 0 ? Math.trunc(rawPage) : 0;
      return (
        <DeclarativeTable
          node={tableNode}
          size={env.size}
          page={currentPage}
          onPageChange={(next) => props.onSetLocalUi(pageKey, String(next))}
        />
      );
    }

    case "Chart": {
      const values = Array.isArray(p.values) ? p.values.map((v) => n(v, 0)) : undefined;
      const from = Array.isArray(p.from) ? p.from.map((v) => n(v, 0)) : undefined;
      const series = Array.isArray(p.series)
        ? (p.series as Array<Record<string, unknown>>).map((sr) => ({
            name: s(sr?.name ?? sr?.label),
            values: Array.isArray(sr?.values)
              ? (sr.values as unknown[]).map((v) => n(v, 0))
              : [],
            ...(sr?.tone ? { tone: sr.tone as ViewTone } : {}),
          }))
        : undefined;
      const chartNode: Extract<ViewNode, { type: "chart" }> = {
        type: "chart",
        chart: (p.chart === "line" || p.chart === "dots" ? p.chart : "bar") as
          | "bar"
          | "line"
          | "dots",
        ...(p.title !== undefined ? { title: s(p.title) } : {}),
        ...(p.unit !== undefined ? { unit: s(p.unit) } : {}),
        labels: Array.isArray(p.labels) ? p.labels.map((l) => s(l)) : [],
        ...(values ? { values } : {}),
        ...(from ? { from } : {}),
        ...(typeof p.max === "number" ? { max: p.max } : {}),
        ...(typeof p.highlight === "string" ? { highlight: p.highlight } : {}),
        ...(p.tone ? { tone: p.tone as ViewTone } : {}),
        ...(series ? { series } : {}),
      };
      return isMicroChart(chartNode, env.size) ? (
        <DeclarativeMicroChart node={chartNode} size={env.size} />
      ) : (
        <DeclarativeChart node={chartNode} />
      );
    }

    case "RangeBar": {
      const ranges = Array.isArray(p.ranges)
        ? (p.ranges as Array<Record<string, unknown>>).map((rg) => ({
            label: s(rg?.label),
            start: n(rg?.start ?? rg?.from, 0),
            end: n(rg?.end ?? rg?.to, 0),
            ...(rg?.tone ? { tone: rg.tone as ViewTone } : {}),
            ...(rg?.meta !== undefined ? { meta: s(rg.meta) } : {}),
          }))
        : [];
      const rangeNode: Extract<ViewNode, { type: "range_bar" }> = {
        type: "range_bar",
        ...(p.label !== undefined ? { label: s(p.label) } : {}),
        min: typeof p.min === "number" ? p.min : 0,
        max: typeof p.max === "number" ? p.max : 100,
        ...(Array.isArray(p.ticks) ? { ticks: p.ticks.map((t) => s(t)) } : {}),
        ranges,
      };
      return <DeclarativeRangeBar node={rangeNode} text={textIdentity} />;
    }

    case "Clock": {
      const timeVal = p.time !== undefined ? n(p.time, env.now) : env.now;
      return (
        <CirClockView
          nowMs={timeVal}
          locale={locale}
          timeZone={timeZone}
          showSeconds={p.showSeconds === true || cir.clock === "1s"}
          label={p.label !== undefined ? s(p.label) : undefined}
        />
      );
    }

    case "Svg":
      return (
        <CirSvgView
          viewBox={typeof p.viewBox === "string" ? p.viewBox : "0 0 24 24"}
          width={typeof p.width === "number" ? p.width : undefined}
          height={typeof p.height === "number" ? p.height : undefined}
          ariaLabel={typeof p.ariaLabel === "string" ? p.ariaLabel : undefined}
          shapes={(Array.isArray(p.shapes) ? p.shapes : []) as CirSvgShape[]}
        />
      );

    case "Media":
      return (
        <CirMediaView
          src={p.src !== undefined ? s(p.src) : undefined}
          alt={p.alt !== undefined ? s(p.alt) : undefined}
          caption={p.caption !== undefined ? s(p.caption) : undefined}
          width={typeof p.width === "number" ? p.width : undefined}
          height={typeof p.height === "number" ? p.height : undefined}
          aspectRatio={typeof p.aspectRatio === "string" ? p.aspectRatio : undefined}
          tile={isTileSize(env.size)}
          fills={env.size === "large"}
        />
      );

    case "LinkCard":
      return (
        <CirLinkCardView
          title={s(p.title ?? p.label)}
          href={s(p.href ?? p.url)}
          detail={p.detail !== undefined ? s(p.detail) : undefined}
          domain={p.domain !== undefined ? s(p.domain) : undefined}
          favicon={p.favicon !== undefined ? s(p.favicon) : undefined}
          ogImage={
            p.ogImage !== undefined
              ? s(p.ogImage)
              : p.image !== undefined
                ? s(p.image)
                : undefined
          }
          compact={p.compact === true}
          onOpenLink={onOpenLink}
        />
      );

    case "Diff": {
      const mode = p.mode === "split" || p.mode === "swipe" ? p.mode : "text";
      if (mode === "split" || mode === "swipe") {
        return <CirDiffScope {...props} node={node} mode={mode} />;
      }
      const segments = Array.isArray(p.segments)
        ? (p.segments as Array<Record<string, unknown>>).map((seg) => ({
            text: s(seg?.text),
            kind: (seg?.kind === "add" || seg?.kind === "del" ? seg.kind : "same") as
              | "add"
              | "del"
              | "same",
          }))
        : [];
      const diffNode: Extract<ViewNode, { type: "diff" }> = {
        type: "diff",
        ...(p.title !== undefined ? { title: s(p.title) } : {}),
        segments,
      };
      return <DeclarativeDiff node={diffNode} text={textIdentity} />;
    }

    case "Tabs":
      return <CirTabs {...props} node={node} />;

    case "Tab":
      return <CirChildren {...props} node={node} />;

    case "Collapse":
      return <CirCollapse {...props} node={node} />;

    case "Toggle": {
      const key = typeof p.bind === "string" ? p.bind : "";
      const checked = key ? cirToBool(env.state[key] ?? false) : false;
      const label = s(p.label);
      const note = p.note !== undefined ? s(p.note) : undefined;
      const change = (next: boolean) => {
        applyBindAndChange(key, next, node.onChange, props);
      };
      return p.style === "check" ? (
        <Checkbox
          size="sm"
          label={label}
          {...(note ? { hint: note } : {})}
          checked={checked}
          onChange={(e) => change(e.target.checked)}
        />
      ) : (
        <Toggle
          size="sm"
          label={label}
          {...(note ? { hint: note } : {})}
          checked={checked}
          onChange={(e) => change(e.target.checked)}
        />
      );
    }

    case "Slider": {
      const key = typeof p.bind === "string" ? p.bind : "";
      const min = typeof p.min === "number" ? p.min : 0;
      const max = typeof p.max === "number" ? p.max : 100;
      const step = typeof p.step === "number" && p.step > 0 ? p.step : 1;
      const raw = key ? env.state[key] : undefined;
      const num = typeof raw === "number" ? raw : cirToNum(raw ?? min);
      const current = Number.isFinite(num) ? Math.max(min, Math.min(max, num)) : min;
      const label = s(p.label);
      const unit = p.unit !== undefined ? s(p.unit) : undefined;
      return (
        <div className="flex min-w-0 flex-col">
          <div className="flex items-baseline justify-between gap-md text-sm">
            <span className="text-secondary">{label}</span>
            <span className="font-medium text-primary">
              {formatFiniteNumber(current)}
              {unit ? <span className="ml-xs text-tertiary">{unit}</span> : null}
            </span>
          </div>
          <Slider
            className="w-full"
            min={min}
            max={max}
            step={step}
            value={current}
            ariaLabel={label}
            formatValue={formatFiniteNumber}
            onValueChange={(next) => {
              if (!Number.isFinite(next)) return;
              applyBindAndChange(key, next, node.onChange, props);
            }}
          />
        </div>
      );
    }

    case "Stepper": {
      const key = typeof p.bind === "string" ? p.bind : "";
      const min = typeof p.min === "number" ? p.min : 0;
      const max = typeof p.max === "number" ? p.max : 100;
      const step = typeof p.step === "number" && p.step > 0 ? p.step : 1;
      const raw = key ? env.state[key] : undefined;
      const num = typeof raw === "number" ? raw : cirToNum(raw ?? min);
      const current = Number.isFinite(num) ? Math.max(min, Math.min(max, num)) : min;
      const label = s(p.label);
      const unit = p.unit !== undefined ? s(p.unit) : undefined;
      const move = (by: number) => {
        applyBindAndChange(
          key,
          (prev) => {
            const pRaw = key ? prev[key] : undefined;
            const pNum = typeof pRaw === "number" ? pRaw : cirToNum(pRaw ?? min);
            const cur = Number.isFinite(pNum)
              ? Math.max(min, Math.min(max, pNum))
              : min;
            return stepNumber(cur, by, min, max);
          },
          node.onChange,
          props
        );
      };
      const keyShape =
        "size-8 rounded-full border-0 p-0 shadow-none disabled:opacity-40";
      return (
        <div className="flex min-w-0 items-center justify-between gap-md">
          <span className="text-md font-medium text-primary">{label}</span>
          <div className="flex shrink-0 items-center gap-xs">
            <Button
              hierarchy="secondary-gray"
              size="medium"
              iconOnly
              className={cx(
                keyShape,
                "bg-[color-mix(in_srgb,var(--color-text-primary)_6%,transparent)] text-primary hover:bg-[color-mix(in_srgb,var(--color-text-primary)_10%,transparent)]"
              )}
              iconLeading={<MinusIcon aria-hidden />}
              aria-label={`${label} −`}
              disabled={current <= min}
              onPress={() => move(-step)}
            />
            <output
              aria-live="polite"
              className="flex min-w-12 items-baseline justify-center gap-xxs text-title-3 font-semibold text-primary tabular-nums"
            >
              {formatFiniteNumber(current)}
              {unit ? (
                <span className="text-sm font-normal text-tertiary">{unit}</span>
              ) : null}
            </output>
            <Button
              hierarchy="secondary-gray"
              size="medium"
              iconOnly
              className={cx(keyShape, PILL.primary, "px-0")}
              iconLeading={<PlusIcon aria-hidden />}
              aria-label={`${label} +`}
              disabled={current >= max}
              onPress={() => move(step)}
            />
          </div>
        </div>
      );
    }

    case "Segmented": {
      const key = typeof p.bind === "string" ? p.bind : "";
      const options = (Array.isArray(p.options) ? p.options : []) as Array<{
        value: string;
        label: unknown;
      }>;
      const raw = key ? env.state[key] : undefined;
      const value =
        typeof raw === "string" && options.some((o) => o.value === raw)
          ? raw
          : raw === ""
            ? ""
            : (options[0]?.value ?? "");
      const label = p.label !== undefined ? s(p.label) : undefined;
      const control = (
        <ButtonGroup
          variant="segmented"
          shape="pill"
          size="medium"
          singleLine
          compact={isTileSize(env.size)}
          aria-label={label ?? key}
          items={options.map((o) => ({ id: o.value, label: s(o.label) }))}
          value={value}
          onChange={(id) => {
            applyBindAndChange(key, id, node.onChange, props);
          }}
        />
      );
      return label ? (
        <div className="flex min-w-0 flex-wrap items-center justify-between gap-md">
          <span className="text-sm text-secondary">{label}</span>
          {control}
        </div>
      ) : (
        <div className="flex min-w-0">{control}</div>
      );
    }

    case "Input": {
      const key = typeof p.bind === "string" ? p.bind : "";
      const value = key ? cirToStr(env.state[key] ?? "") : "";
      return (
        <CirInputView
          value={value}
          placeholder={p.placeholder !== undefined ? s(p.placeholder) : undefined}
          label={p.label !== undefined ? s(p.label) : undefined}
          clearable={p.clearable !== false}
          onChange={(next) => {
            applyBindAndChange(key, next, node.onChange, props);
          }}
        />
      );
    }

    case "Button": {
      if (
        !cirShowsHandler(cir, node.onPress, env.size, props.onExpand, props.onRefresh)
      )
        return null;
      const variant = typeof p.variant === "string" ? p.variant : "secondary";
      const buttonRefreshing =
        Boolean(props.refreshing) && cirHasRefreshOp(cir, node.onPress);
      return (
        <CirActionButton
          isRefreshing={buttonRefreshing}
          label={s(p.label)}
          className={cx("shrink-0", PILL[variant] ?? PILL.secondary)}
          onPress={() => {
            if (buttonRefreshing) return false;
            return invokeCirHandler(node.onPress, props);
          }}
        />
      );
    }

    default:
      return node.children?.length ? (
        <div className="flex min-w-0 flex-col gap-md">
          <CirChildren {...props} node={node} />
        </div>
      ) : null;
  }
}

function CirScopedChildren({
  childRoom,
  ...props
}: Omit<CirNodeProps, "nodeIdx"> & { node: CirNode; childRoom: number }) {
  const { cir, node, nodePath, env, localUi } = props;
  if (node.each) {
    const listVal = evalCirExpr(cir, node.each.listExpr, env).value;
    if (!Array.isArray(listVal)) return null;
    const lim = Math.min(listVal.length, CIR_MAX_LIST_ITEMS);
    const tplIdx = node.each.templateNode;
    const tpl = cir.nodes[tplIdx];
    return (
      <>
        {listVal.slice(0, lim).map((item, idx) => {
          const itemPath = `${nodePath}#${idx}`;
          const itemEnv: CirEnv = { ...env, item, index: idx };
          const scopeLead = tpl
            ? computeCirScopeLeadWidth(
                cir,
                tpl,
                itemPath,
                itemEnv,
                localUi,
                childRoom,
                true
              )
            : 0;
          return (
            <LeadRail.Provider key={idx} value={scopeLead}>
              <RenderCirNode
                {...props}
                nodeIdx={tplIdx}
                nodePath={itemPath}
                env={itemEnv}
              />
            </LeadRail.Provider>
          );
        })}
      </>
    );
  }
  const kids = node.children ?? [];
  return (
    <>
      {kids.map((childIdx, i) => {
        const childPath = `${nodePath}.${i}`;
        const child = cir.nodes[childIdx];
        const scopeLead = child
          ? computeCirScopeLeadWidth(
              cir,
              child,
              childPath,
              env,
              localUi,
              childRoom,
              true
            )
          : 0;
        return (
          <LeadRail.Provider key={`${childIdx}-${i}`} value={scopeLead}>
            <RenderCirNode {...props} nodeIdx={childIdx} nodePath={childPath} />
          </LeadRail.Provider>
        );
      })}
    </>
  );
}

function CirRowScope({
  gap,
  align,
  justify,
  ...props
}: CirNodeProps & {
  node: CirNode;
  gap: string;
  align: string;
  justify: string | undefined;
}) {
  const { cir, node, env } = props;
  const p = node.props ?? {};
  const outerRoom = useContext(Room) || VIEW_ROOM[env.size];
  let visibleCount = 0;
  if (node.each) {
    const listVal = evalCirExpr(cir, node.each.listExpr, env).value;
    const tpl = cir.nodes[node.each.templateNode];
    if (Array.isArray(listVal) && tpl) {
      const lim = Math.min(listVal.length, CIR_MAX_LIST_ITEMS);
      for (let i = 0; i < lim; i++) {
        const itemEnv: CirEnv = { ...env, item: listVal[i] ?? null, index: i };
        if (cirWhen(cir, itemEnv, tpl)) visibleCount += 1;
      }
    }
  } else {
    visibleCount = (node.children ?? []).filter((idx) => {
      const child = cir.nodes[idx];
      return Boolean(child && cirWhen(cir, env, child));
    }).length;
  }
  const gapPx = GAP_PX[gap] ?? GAP_PX.md ?? 8;
  const childRoom =
    visibleCount > 1
      ? Math.max(0, Math.floor((outerRoom - gapPx * (visibleCount - 1)) / visibleCount))
      : outerRoom;
  return (
    <div
      className={cx(
        "flex min-w-0 flex-row",
        GAP[gap] ?? GAP.md,
        p.wrap === false ? "flex-nowrap" : "flex-wrap",
        align === "start"
          ? "items-start"
          : align === "end"
            ? "items-end"
            : "items-center",
        justify === "between" && "justify-between",
        justify === "end" && "justify-end"
      )}
    >
      <Room.Provider value={childRoom}>
        <CirScopedChildren {...props} childRoom={childRoom} />
      </Room.Provider>
    </div>
  );
}

function CirDiffScope({
  mode,
  ...props
}: CirNodeProps & { node: CirNode; mode: "split" | "swipe" }) {
  const { cir, node, nodePath, env, localUi } = props;
  const p = node.props ?? {};
  const s = (raw: unknown) => cirStr(cir, env, raw);
  const outerRoom = useContext(Room) || VIEW_ROOM[env.size];
  const paneRoom =
    mode === "split"
      ? Math.max(80, Math.floor((outerRoom - 8) / 2 - 24))
      : Math.max(80, outerRoom - 24);
  const kids = node.children ?? [];
  const beforeIdx = kids[0];
  const afterIdx = kids[1];
  const beforeChild = beforeIdx !== undefined ? cir.nodes[beforeIdx] : undefined;
  const afterChild = afterIdx !== undefined ? cir.nodes[afterIdx] : undefined;
  const beforeLead = beforeChild
    ? computeCirScopeLeadWidth(
        cir,
        beforeChild,
        `${nodePath}.d0`,
        env,
        localUi,
        paneRoom,
        true
      )
    : 0;
  const afterLead = afterChild
    ? computeCirScopeLeadWidth(
        cir,
        afterChild,
        `${nodePath}.d1`,
        env,
        localUi,
        paneRoom,
        true
      )
    : 0;
  const beforeNode =
    beforeIdx !== undefined ? (
      <Room.Provider value={paneRoom}>
        <LeadRail.Provider value={beforeLead}>
          <RenderCirNode {...props} nodeIdx={beforeIdx} nodePath={`${nodePath}.d0`} />
        </LeadRail.Provider>
      </Room.Provider>
    ) : (
      <p className="m-0 text-sm text-secondary">{s(p.before)}</p>
    );
  const afterNode =
    afterIdx !== undefined ? (
      <Room.Provider value={paneRoom}>
        <LeadRail.Provider value={afterLead}>
          <RenderCirNode {...props} nodeIdx={afterIdx} nodePath={`${nodePath}.d1`} />
        </LeadRail.Provider>
      </Room.Provider>
    ) : (
      <p className="m-0 text-sm text-secondary">{s(p.after)}</p>
    );
  const bindKey = typeof p.bind === "string" ? p.bind : undefined;
  const boundVal =
    bindKey !== undefined && typeof env.state[bindKey] === "number"
      ? (env.state[bindKey] as number)
      : undefined;
  return (
    <CirSplitOrSwipeDiff
      mode={mode}
      title={p.title !== undefined ? s(p.title) : undefined}
      beforeLabel={p.beforeLabel !== undefined ? s(p.beforeLabel) : undefined}
      afterLabel={p.afterLabel !== undefined ? s(p.afterLabel) : undefined}
      beforeNode={beforeNode}
      afterNode={afterNode}
      initial={typeof p.initial === "number" ? p.initial : undefined}
      value={boundVal}
      onChange={(ratio) => {
        applyBindAndChange(bindKey ?? "", ratio, node.onChange, props);
      }}
    />
  );
}

function figureMinSizeFor(size: ViewSize): FigureSize {
  if (size === "small" || size === "medium") return 12;
  if (size === "large") return 13;
  return 15;
}

let cachedMetricMeasureRev = -1;
const cachedMetricWidthMap = new Map<string, number>();

let cachedTextLinesRev = -1;
const cachedTextLinesMap = new Map<string, number>();

/** Measures wrapped line count for body/caption/heading/title/label/mono text using its real font weight & normal tracking. */
function measureTextDomLines(
  text: string,
  role: string,
  fontSize: number,
  lineH: number,
  avail: number,
  fontRev: number
): number {
  if (!text.trim()) return 1;
  const fallback = () => Math.max(1, Math.ceil((fontSize * textEms(text)) / avail));
  if (
    typeof document === "undefined" ||
    (typeof navigator !== "undefined" && /jsdom/i.test(navigator.userAgent))
  ) {
    return fallback();
  }
  if (cachedTextLinesRev !== fontRev) {
    cachedTextLinesRev = fontRev;
    cachedTextLinesMap.clear();
  }
  const availKey = Math.floor(avail);
  const key = `${role}:${fontSize}:${lineH}:${availKey}:${text}`;
  const hit = cachedTextLinesMap.get(key);
  if (hit !== undefined) return hit;
  let probe = document.getElementById("comma-duv-text-probe") as HTMLDivElement | null;
  if (!probe) {
    probe = document.createElement("div");
    probe.id = "comma-duv-text-probe";
    probe.setAttribute("aria-hidden", "true");
    probe.style.position = "fixed";
    probe.style.visibility = "hidden";
    probe.style.pointerEvents = "none";
    probe.style.top = "-9999px";
    probe.style.left = "-9999px";
    probe.style.whiteSpace = "normal";
    probe.style.overflowWrap = "break-word";
    probe.style.boxSizing = "border-box";
    document.body.appendChild(probe);
  }
  probe.style.width = `${avail}px`;
  probe.style.fontSize = `${fontSize}px`;
  probe.style.lineHeight = `${lineH}px`;
  probe.style.fontWeight =
    role === "title" || role === "heading" ? "600" : role === "label" ? "500" : "400";
  probe.style.letterSpacing = role === "label" ? "0.04em" : "normal";
  probe.style.textTransform = role === "label" ? "uppercase" : "none";
  probe.style.fontFamily =
    role === "mono"
      ? "var(--font-mono, ui-monospace, monospace)"
      : "var(--font-sans, inherit)";
  probe.textContent = text;
  const h = probe.getBoundingClientRect().height;
  probe.textContent = "";
  const lines = h > 0 ? Math.max(1, Math.round(h / lineH)) : fallback();
  if (cachedTextLinesMap.size > 512) cachedTextLinesMap.clear();
  cachedTextLinesMap.set(key, lines);
  return lines;
}

function measureMetricDomWidth(
  text: string,
  fontSize: number,
  tabular: boolean,
  fontRev: number,
  isTile = true
): number {
  if (!text) return 0;
  if (typeof document === "undefined") return fontSize * textEms(text);
  if (cachedMetricMeasureRev !== fontRev) {
    cachedMetricMeasureRev = fontRev;
    cachedMetricWidthMap.clear();
  }
  const key = `${fontSize}:${tabular ? 1 : 0}:${isTile ? 1 : 0}:${text}`;
  const hit = cachedMetricWidthMap.get(key);
  if (hit !== undefined) return hit;
  let probe = document.getElementById(
    "comma-duv-metric-probe"
  ) as HTMLSpanElement | null;
  if (!probe) {
    probe = document.createElement("span");
    probe.id = "comma-duv-metric-probe";
    probe.setAttribute("aria-hidden", "true");
    probe.style.position = "fixed";
    probe.style.visibility = "hidden";
    probe.style.pointerEvents = "none";
    probe.style.top = "-9999px";
    probe.style.left = "-9999px";
    probe.style.whiteSpace = "nowrap";
    document.body.appendChild(probe);
  }
  const typeClass =
    FIGURE_TYPE[fontSize as FigureSize] ??
    (fontSize >= 15 ? "text-md" : fontSize >= 13 ? "text-sm" : "text-xs");
  probe.style.fontSize = fontSize < 12 ? `${fontSize}px` : "";
  probe.className = cx(
    "font-sans tracking-tight whitespace-nowrap",
    isTile ? "font-medium" : "font-semibold",
    tabular && "tabular-nums",
    typeClass
  );
  probe.textContent = text;
  const measured = probe.getBoundingClientRect().width;
  probe.textContent = "";
  probe.style.fontSize = "";
  const width = measured > 0 ? measured : fontSize * textEms(text);
  if (cachedMetricWidthMap.size >= 512) cachedMetricWidthMap.clear();
  cachedMetricWidthMap.set(key, width);
  return width;
}

/**
 * Fits a metric figure to `room`, stepping through the 8-step ladder down to `minSize`
 * and—when `allowExtreme` is true (Stage 4 single-column fallback with unit hidden)—
 * scaling proportionally down to 6px so trailing digits are never silently clipped.
 */
function fitFigurePx(
  value: string,
  unit: string,
  room: number,
  cap: number,
  minSize: FigureSize,
  measureWidth: (text: string, fontSize: number, tabular: boolean) => number,
  allowExtreme: boolean
): number {
  const stepped = figureSize(
    value,
    unit,
    room,
    (cap > 0 ? Math.min(36, Math.max(12, Math.round(cap))) : 36) as FigureSize,
    { minSize, measureWidth }
  );
  const res = cap > 0 && cap < stepped ? cap : stepped;
  if (allowExtreme && !unit && value && room > 1.5) {
    const wFloor = figureWidth(value, "", res, measureWidth);
    if (wFloor > room) {
      let scaled = Math.max(
        6,
        Math.min(res, Math.floor((res * (room - 1.5)) / Math.max(1, wFloor - 1.5)))
      );
      while (scaled > 6 && figureWidth(value, "", scaled, measureWidth) > room) {
        scaled -= 0.5;
      }
      return scaled;
    }
  }
  return res;
}

function isPureMetricCirNode(
  cir: CirPayload,
  idx: number,
  env: CirEnv,
  depth = 0
): boolean {
  if (depth > 4) return false;
  const node = cir.nodes[idx];
  if (!node || !cirWhen(cir, env, node)) return true;
  if (node.type === "Metric") return true;
  if (node.type === "Inset" || node.type === "Stack") {
    const kids = (node.children ?? []).filter((ci) => {
      const cn = cir.nodes[ci];
      return Boolean(cn && cirWhen(cir, env, cn));
    });
    return (
      kids.length > 0 &&
      kids.every((ci) => isPureMetricCirNode(cir, ci, env, depth + 1))
    );
  }
  if (node.type === "Match") {
    const target = resolveMatchCase(node.cases, env.size);
    if (target === undefined) return false;
    const list = Array.isArray(target) ? target : [target];
    return (
      list.length > 0 &&
      list.every((ci) => isPureMetricCirNode(cir, ci, env, depth + 1))
    );
  }
  return false;
}

function collectCirGridMetrics(
  cir: CirPayload,
  indices: readonly number[],
  basePath: string,
  env: CirEnv,
  inInset: boolean,
  out: Array<{ value: string; unit: string; inInset: boolean; slotKey: string }>,
  depth = 0
): void {
  if (depth > 16) return;
  for (let i = 0; i < indices.length; i++) {
    const idx = indices[i]!;
    const childPath = `${basePath}.${i}`;
    const child = cir.nodes[idx];
    if (!child || !cirWhen(cir, env, child)) continue;
    if (child.type === "Metric") {
      const cp = child.props ?? {};
      const rv = cirVal(cir, env, cp.value);
      const val = typeof rv === "number" ? rv : cirToStr(rv);
      const unit = cp.unit !== undefined ? cirStr(cir, env, cp.unit) : "";
      const words = figureWords(val, unit);
      out.push({
        value: words.value,
        unit: words.unit,
        inInset,
        slotKey: `${childPath}:v`,
      });
    } else if (child.type === "Inset") {
      collectCirGridMetrics(
        cir,
        child.children ?? [],
        childPath,
        env,
        true,
        out,
        depth + 1
      );
    } else if (child.type === "Stack") {
      if (child.each) {
        const listVal = evalCirExpr(cir, child.each.listExpr, env).value;
        const tplIdx = child.each.templateNode;
        if (Array.isArray(listVal)) {
          const lim = Math.min(listVal.length, CIR_MAX_LIST_ITEMS);
          for (let j = 0; j < lim; j++) {
            collectCirGridMetrics(
              cir,
              [tplIdx],
              `${childPath}#${j}`,
              { ...env, item: listVal[j] ?? null, index: j },
              inInset,
              out,
              depth + 1
            );
          }
        }
      } else {
        collectCirGridMetrics(
          cir,
          child.children ?? [],
          childPath,
          env,
          inInset,
          out,
          depth + 1
        );
      }
    } else if (child.type === "Match") {
      const target = resolveMatchCase(child.cases, env.size);
      if (target !== undefined) {
        const list = Array.isArray(target) ? target : [target];
        collectCirGridMetrics(
          cir,
          list,
          `${childPath}.m`,
          env,
          inInset,
          out,
          depth + 1
        );
      }
    }
  }
}

function CirGrid(props: CirNodeProps & { node: CirNode }) {
  const { cir, node, nodePath, env } = props;
  const p = node.props ?? {};
  const rawCols = Math.min(
    8,
    Math.max(1, typeof p.cols === "number" ? Math.trunc(p.cols) : 2)
  );
  // Scheme C conservative fallback: cap Small tile Grids to at most 2 columns.
  const baseCols = env.size === "small" && rawCols > 2 ? 2 : rawCols;
  const kids = node.children ?? [];
  const rawEach = node.each ? evalCirExpr(cir, node.each.listExpr, env).value : null;
  const resolvedKids = node.each
    ? (Array.isArray(rawEach) ? rawEach.slice(0, CIR_MAX_LIST_ITEMS) : []).map(
        (item, index) => ({
          idx: node.each!.templateNode,
          env: { ...env, item, index } as CirEnv,
          path: `${nodePath}#${index}`,
        })
      )
    : kids.map((idx, i) => ({ idx, env, path: `${nodePath}.${i}` }));
  const shownKids = resolvedKids.filter((kid) => {
    const child = cir.nodes[kid.idx];
    return Boolean(child && cirWhen(cir, kid.env, child));
  });
  const shownNodes = shownKids.map((kid) => cir.nodes[kid.idx]!);
  const wells = shownNodes.some((child) => child.type === "Inset");
  const tile = isTileSize(env.size);
  const outerRoom = useContext(Room) || VIEW_ROOM[env.size];
  const fontRev = useContext(LeadFontRev);
  const roll = useContext(MetricRoll);
  const measureWidth = useMemo(
    () => (text: string, fontSize: number, tabular: boolean) =>
      measureMetricDomWidth(text, fontSize, tabular, fontRev, tile),
    [fontRev, tile]
  );
  const explicitXl = p.gap === "xl";
  const colGapFor = (c: number) => {
    if (wells) return 8;
    if (tile && !explicitXl && c >= 4) return 8;
    if (tile && !explicitXl && c === 3) return 12;
    return 16;
  };
  const minSize = figureMinSizeFor(env.size);
  const collected: Array<{
    value: string;
    unit: string;
    inInset: boolean;
    slotKey: string;
  }> = [];
  if (node.each) {
    for (const kid of shownKids) {
      collectCirGridMetrics(cir, [kid.idx], kid.path, kid.env, false, collected);
    }
  } else {
    collectCirGridMetrics(cir, kids, nodePath, env, false, collected);
  }
  const metricsOverflow = (c: number) => {
    const cg = colGapFor(c);
    const colRoom = Math.max(0, (outerRoom - (c - 1) * cg) / c);
    return collected.some((m) => {
      const avail = Math.max(0, colRoom - (m.inInset ? 16 : 0));
      return figureWidth(m.value, "", minSize, measureWidth) > avail;
    });
  };
  const pureMetricGrid =
    shownKids.length > 0 &&
    shownKids.every((kid) => isPureMetricCirNode(cir, kid.idx, kid.env, 0));
  let cols = baseCols;
  if (tile && (pureMetricGrid || collected.length > 0)) {
    // Stage 3: 3/4-col Grid containing Metric overflows at minSize (unit hidden) -> fold to 2 cols
    if (cols >= 3 && metricsOverflow(cols)) {
      cols = 2;
    }
    // Stage 4a: 2-col Grid still overflows at minSize (ultra-long amount) -> fold to 1 col
    if (cols === 2 && metricsOverflow(2)) {
      cols = 1;
    }
  }
  const colGap = colGapFor(cols);
  const room = Math.max(0, (outerRoom - (cols - 1) * colGap) / cols);
  const around = useContext(FigureCap);
  const smallMultiRow = env.size === "small" && shownKids.length > 2;
  const cap =
    around > 0
      ? smallMultiRow
        ? Math.min(around, 20)
        : around
      : smallMultiRow
        ? 20
        : cols >= 3 || (tile && wells)
          ? 24
          : tile
            ? 36
            : 30;
  const prevValuesRef = useRef<Map<string, string>>(new Map());
  const rollLockRef = useRef<{ sig: string; px: number } | null>(null);
  const sig = `${cols}:${Math.round(room)}:${collected.map((m) => `${m.value};${m.unit}`).join("|")}`;
  let same: number;
  if (rollLockRef.current && rollLockRef.current.sig === sig) {
    same = rollLockRef.current.px;
  } else {
    let sizePx = cap;
    let hasRoll = false;
    for (const m of collected) {
      const avail = Math.max(0, room - (m.inInset ? 16 : 0));
      const unitFits =
        !tile ||
        !m.unit ||
        figureWidth(m.value, m.unit, minSize, measureWidth) <= avail;
      const uEff = unitFits ? m.unit : "";
      sizePx = Math.min(
        sizePx,
        fitFigurePx(m.value, uEff, avail, sizePx, minSize, measureWidth, !uEff)
      );
      const slotEntry = roll?.isRefresh ? roll.slots?.get(m.slotKey) : undefined;
      const slotVal =
        slotEntry && typeof (slotEntry as { value?: unknown }).value === "string"
          ? (slotEntry as { value: string }).value
          : undefined;
      const fromVal = slotVal ?? prevValuesRef.current.get(m.slotKey);
      if (fromVal && fromVal !== m.value) {
        hasRoll = true;
        const fromUnitFits =
          !tile ||
          !m.unit ||
          figureWidth(fromVal, m.unit, minSize, measureWidth) <= avail;
        const fromU = fromUnitFits ? m.unit : "";
        sizePx = Math.min(
          sizePx,
          fitFigurePx(fromVal, fromU, avail, sizePx, minSize, measureWidth, !fromU)
        );
      }
    }
    const nextPrev = new Map<string, string>();
    for (const m of collected) nextPrev.set(m.slotKey, m.value);
    prevValuesRef.current = nextPrev;
    same = collected.length > 0 ? sizePx : cap;
    rollLockRef.current = hasRoll ? { sig, px: same } : null;
  }
  const level = shownNodes.length > 1 && shownNodes.every((c) => c.type === "Metric");
  // Wells of figures alone share a tile's spare height no further than keeps their figures company.
  const lines = Math.ceil(shownNodes.length / cols);
  const wellsMost =
    wells &&
    env.size === "large" &&
    shownNodes.every(
      (c) =>
        c.type === "Inset" &&
        (c.children ?? []).every((idx) => cir.nodes[idx]?.type === "Metric")
    )
      ? lines * WELL_MOST + (lines - 1) * (GAP_PX[(p.gap as string) ?? "sm"] ?? 6)
      : undefined;
  // What stands beside a gauge is centred on it: a ring has no first line to share.
  const round = !wells && shownNodes.some((c) => c.type === "Gauge");
  const colGapClass = colGap <= 8 ? "gap-x-md" : colGap <= 12 ? "gap-x-lg" : "gap-x-xl";
  return (
    <div
      data-well={wells || undefined}
      className={cx(
        "grid min-w-0 [&>*]:min-w-0 [&>*]:overflow-x-clip",
        wells
          ? cx(GAP[(p.gap as string) ?? "sm"], env.size === "large" && "shrink-0 grow")
          : cx(
              colGapClass,
              p.gap ? GAP[p.gap as string] : smallMultiRow ? "gap-y-xs" : GAP.lg
            ),
        round && "items-center"
      )}
      style={{
        gridTemplateColumns: `repeat(${cols}, minmax(0, 1fr))`,
        ...(wellsMost !== undefined ? { maxHeight: wellsMost } : {}),
      }}
    >
      <Room.Provider value={room}>
        <FigureCap.Provider value={same}>
          <Level.Provider value={level}>
            <TileClip.Provider value={null}>
              <MediumSideVisual.Provider value={false}>
                <CirScopedChildren {...props} node={node} childRoom={room} />
              </MediumSideVisual.Provider>
            </TileClip.Provider>
          </Level.Provider>
        </FigureCap.Provider>
      </Room.Provider>
    </div>
  );
}

const WELLS_OUT =
  "[&>[data-stack]>[data-well]]:-mx-md [&>[data-well]]:-mx-md [&>[data-well]]:w-[calc(100%+2*var(--spacing-md))]";
const CUT = "[&>[inert]]:invisible";

type CirChildEntry = { idx: number; path: string };

const SMALL_PAIRED_BLOCKS = new Set([
  "Chart",
  "Gauge",
  "Progress",
  "Media",
  "Kv",
  "List",
  "Table",
  "Grid",
  "Inset",
  "RangeBar",
  "Svg",
  "Diff",
  "Stack",
  "Row",
]);

function cirIsHeadingNode(node: CirNode | undefined): boolean {
  if (!node || node.type !== "Text") return false;
  const role = node.props?.role;
  return (
    role === "label" ||
    role === "heading" ||
    (node.props?.bold === true && (role === undefined || role === "caption"))
  );
}

function cirIsPairedBlockNode(node: CirNode | undefined): boolean {
  return Boolean(node && SMALL_PAIRED_BLOCKS.has(node.type));
}

function cirIsTrendVisual(node: CirNode | undefined): boolean {
  if (!node) return false;
  if (node.type === "Gauge") return true;
  if (node.type === "Chart" && node.props?.chart !== "dots") {
    const p = node.props ?? {};
    if (!Array.isArray(p.labels) || p.labels.length === 0) return false;
    if (Array.isArray(p.series)) {
      if (p.series.length === 0) return false;
      const first = p.series[0] as Record<string, unknown> | undefined;
      return Array.isArray(first?.values) && first.values.length > 0;
    }
    return Array.isArray(p.values) && p.values.length > 0;
  }
  return false;
}

function cirIsTabsNode(
  cir: CirPayload,
  nodeIdx: number,
  env: CirEnv,
  depth = 0
): boolean {
  if (depth > CIR_TREE_MAX_DEPTH) return false;
  const node = cir.nodes[nodeIdx];
  if (!node || !cirWhen(cir, env, node)) return false;
  if (node.type === "Tabs") return true;
  if (node.type === "Match") {
    const target = resolveMatchCase(node.cases, env.size);
    if (target === undefined) return false;
    const list = Array.isArray(target) ? target : [target];
    return list.some((idx) => cirIsTabsNode(cir, idx, env, depth + 1));
  }
  return false;
}

function cirVisibleEntries(
  cir: CirPayload,
  kids: readonly number[],
  basePath: string,
  env: CirEnv,
  sep = ".",
  startDepth = 0
): CirChildEntry[] {
  const out: CirChildEntry[] = [];
  const pushNode = (idx: number, path: string, depth: number) => {
    if (depth > CIR_TREE_MAX_DEPTH) return;
    const node = cir.nodes[idx];
    if (!node || !cirWhen(cir, env, node)) return;
    if (node.type === "Match") {
      const target = resolveMatchCase(node.cases, env.size);
      if (target === undefined) return;
      const list = Array.isArray(target) ? target : [target];
      for (let i = 0; i < list.length; i++) {
        pushNode(list[i]!, `${path}.m${i}`, depth + 1);
      }
      return;
    }
    out.push({ idx, path });
  };
  for (let i = 0; i < kids.length; i++) {
    pushNode(kids[i]!, `${basePath}${sep}${i}`, startDepth);
  }
  return out;
}

/**
 * Single source of truth for a tile `Surface`'s visible top-level children:
 * recursively expands `<Match>` nodes and unwraps a single default `<Stack>`
 * (`!each`, default/stretch alignment) up to `CIR_TREE_MAX_DEPTH` (20).
 */
function resolveSurfaceTileEntries(
  cir: CirPayload,
  surfaceNode: CirNode,
  basePath: string,
  env: CirEnv
): CirChildEntry[] {
  let entries = cirVisibleEntries(cir, surfaceNode.children ?? [], basePath, env, ".");
  for (let depth = 0; depth < CIR_TREE_MAX_DEPTH && entries.length === 1; depth++) {
    const sole = entries[0]!;
    const only = cir.nodes[sole.idx];
    if (
      only?.type === "Stack" &&
      !only.each &&
      (!only.props?.align || only.props.align === "stretch")
    ) {
      entries = cirVisibleEntries(
        cir,
        only.children ?? [],
        sole.path,
        env,
        ".s",
        depth + 1
      );
    } else {
      break;
    }
  }
  return entries;
}

/** Single source of truth for Small tile micro-chart min-height (matches Pion `duv_small_chart_min_h`). */
function smallChartMinHeightPx(hasTitle: boolean, multiSeries: boolean): number {
  if (hasTitle) return multiSeries ? 70 : 54;
  return multiSeries ? 52 : 24;
}

function matchMediumMetricVisual(
  cir: CirPayload,
  entries: readonly CirChildEntry[] | null,
  env: CirEnv
): { left: CirChildEntry; right: CirChildEntry[] } | null {
  if (env.size !== "medium" || !entries) return null;
  if (
    entries.length === 2 &&
    cir.nodes[entries[0]!.idx]?.type === "Metric" &&
    cirIsTrendVisual(cir.nodes[entries[1]!.idx])
  ) {
    return { left: entries[0]!, right: [entries[1]!] };
  }
  if (
    entries.length === 3 &&
    cir.nodes[entries[0]!.idx]?.type === "Metric" &&
    cirIsHeadingNode(cir.nodes[entries[1]!.idx]) &&
    cirIsTrendVisual(cir.nodes[entries[2]!.idx])
  ) {
    return { left: entries[0]!, right: [entries[1]!, entries[2]!] };
  }
  return null;
}

type TilePartGroup =
  | { kind: "single"; item: CirChildEntry }
  | { kind: "group"; items: [CirChildEntry, CirChildEntry] };

function groupTileParts(
  cir: CirPayload,
  entries: readonly CirChildEntry[],
  isTile: boolean
): TilePartGroup[] {
  if (!isTile) {
    return entries.map((item) => ({ kind: "single", item }));
  }
  const out: TilePartGroup[] = [];
  for (let i = 0; i < entries.length; ) {
    const cur = entries[i]!;
    const next = entries[i + 1];
    if (
      next &&
      cirIsHeadingNode(cir.nodes[cur.idx]) &&
      cirIsPairedBlockNode(cir.nodes[next.idx])
    ) {
      out.push({ kind: "group", items: [cur, next] });
      i += 2;
    } else {
      out.push({ kind: "single", item: cur });
      i += 1;
    }
  }
  return out;
}

/**
 * Pure single-pass deterministic tile height budget planner (isomorphic to Pion `duv_plan_tile_groups`).
 * Returns `keptFlags` (unmounted when false -> zero dead whitespace) and `hiddenCount` (non-divider groups).
 */
export function computeVisibleBudget(
  minHeights: readonly number[],
  isDividerFlags: readonly boolean[],
  bodyMaxH: number,
  bodyGap: number,
  overflowH: number
): { keptFlags: boolean[]; hiddenCount: number } {
  const n = minHeights.length;
  const vis = minHeights.map((h) => h > 0);
  let totalAll = 0;
  let visCount = 0;
  for (let i = 0; i < n; i++) {
    if (vis[i]) {
      if (visCount > 0) totalAll += bodyGap;
      totalAll += minHeights[i]!;
      visCount += 1;
    }
  }
  if (bodyMaxH <= 0 || totalAll <= bodyMaxH + 0.5) {
    const kept = [...vis];
    for (let j = n - 1; j >= 0; j--) {
      if (kept[j]) {
        if (isDividerFlags[j]) kept[j] = false;
        else break;
      }
    }
    return { keptFlags: kept, hiddenCount: 0 };
  }
  const reserve = overflowH > 0 ? bodyGap + overflowH : 0;
  const budget = Math.max(0, bodyMaxH - reserve);
  const kept = Array.from({ length: n }, () => false);
  let used = 0;
  let keptAny = false;
  for (let i = 0; i < n; i++) {
    if (!vis[i]) continue;
    const need = (keptAny ? bodyGap : 0) + minHeights[i]!;
    if (!keptAny || used + need <= budget + 0.5) {
      kept[i] = true;
      used += need;
      keptAny = true;
    } else {
      break;
    }
  }
  for (let j = n - 1; j >= 0; j--) {
    if (kept[j]) {
      if (isDividerFlags[j]) kept[j] = false;
      else break;
    }
  }
  let hiddenCount = 0;
  for (let i = 0; i < n; i++) {
    if (vis[i] && !kept[i] && !isDividerFlags[i]) hiddenCount += 1;
  }
  return { keptFlags: kept, hiddenCount };
}

function estimateCirNodeMinH(
  cir: CirPayload,
  nodeIdx: number,
  env: CirEnv,
  room: number,
  fontRev: number,
  depth = 0,
  capPx = 0
): number {
  if (depth > 16) return 0;
  const node = cir.nodes[nodeIdx];
  if (!node || !cirWhen(cir, env, node)) return 0;
  const p = node.props ?? {};
  const tile = isTileSize(env.size);
  const compact = tile;
  switch (node.type) {
    case "Divider":
      return 1;
    case "Text": {
      const role = typeof p.role === "string" ? p.role : "body";
      const fontSize =
        role === "label"
          ? 11
          : role === "title"
            ? 15
            : role === "caption" || role === "mono"
              ? 12
              : 13;
      const lineH =
        role === "label"
          ? 16
          : role === "title"
            ? 22
            : role === "caption" || role === "mono"
              ? SUB_LINE
              : 20;
      const text = p.text !== undefined ? cirStr(cir, env, p.text) : "";
      if (!text.trim()) return lineH;
      const avail = Math.max(40, room);
      const maxLines =
        typeof p.lines === "number" && p.lines > 0 ? Math.trunc(p.lines) : 0;
      let lines = measureTextDomLines(text, role, fontSize, lineH, avail, fontRev);
      if (maxLines > 0 && lines > maxLines) lines = maxLines;
      return lines * lineH;
    }
    case "Metric": {
      const hasLab = p.label !== undefined && cirStr(cir, env, p.label) !== "";
      const hasFoot = p.delta !== undefined || p.caption !== undefined;
      const labH = hasLab ? (env.size === "small" ? 14 : 16) + 2 : 0;
      const rv = cirVal(cir, env, p.value);
      const val = typeof rv === "number" ? rv : cirToStr(rv);
      const unit = p.unit !== undefined ? cirStr(cir, env, p.unit) : "";
      const words = figureWords(val, unit);
      const minSize = figureMinSizeFor(env.size);
      const mw = (t: string, fs: number, tab: boolean) =>
        measureMetricDomWidth(t, fs, tab, fontRev, tile);
      const uFits =
        !tile ||
        !words.unit ||
        figureWidth(words.value, words.unit, minSize, mw) <= room;
      const px = fitFigurePx(
        words.value,
        uFits ? words.unit : "",
        room,
        capPx > 0 ? capPx : tile ? 36 : 30,
        minSize,
        mw,
        !uFits || !words.unit
      );
      const figLineH =
        px >= 36
          ? 40
          : px >= 30
            ? 34
            : px >= 24
              ? 28
              : px >= 20
                ? 24
                : px >= 18
                  ? 22
                  : px >= 15
                    ? 20
                    : px >= 13
                      ? 18
                      : px >= 12
                        ? 16
                        : Math.ceil(px * 1.25);
      const footH = hasFoot ? (env.size === "small" ? 0 : 2) + 16 + 2 : 0;
      return labH + figLineH + footH;
    }
    case "Badge":
      return 20;
    case "Button":
      return 28;
    case "List": {
      const entries = resolveCirListEntries(cir, node, env);
      if (entries.length === 0) return 0;
      const rowPad = compact ? 12 : 16;
      const rowH = (i: number) => {
        const sub = entries[i]!.itemNode.props?.subtitle;
        const hasSub =
          sub !== undefined && cirStr(cir, entries[i]!.itemEnv, sub).trim() !== "";
        return ROW_LINE + rowPad + (hasSub ? SUB_LINE : 0) + (i > 0 ? 1 : 0);
      };
      return rowH(0);
    }
    case "Table": {
      const rows = Array.isArray(p.rows) ? p.rows : [];
      if (rows.length === 0) return 0;
      const head = 28;
      const rh = 34;
      return head + rh;
    }
    case "Stack":
    case "Inset": {
      const gap =
        GAP_PX[(p.gap as string) ?? (node.type === "Inset" ? "sm" : "md")] ?? 8;
      const innerRoom = node.type === "Inset" ? Math.max(0, room - 24) : room;
      const rawEach = node.each
        ? evalCirExpr(cir, node.each.listExpr, env).value
        : null;
      const resolvedKids = node.each
        ? (Array.isArray(rawEach) ? rawEach.slice(0, CIR_MAX_LIST_ITEMS) : []).map(
            (item, index) => ({
              idx: node.each!.templateNode,
              env: { ...env, item, index } as CirEnv,
            })
          )
        : (node.children ?? []).map((idx) => ({ idx, env }));
      let sum = 0;
      let count = 0;
      for (const kid of resolvedKids) {
        const ch = estimateCirNodeMinH(
          cir,
          kid.idx,
          kid.env,
          innerRoom,
          fontRev,
          depth + 1,
          capPx
        );
        if (ch > 0) {
          if (count > 0) sum += gap;
          sum += ch;
          count += 1;
        }
      }
      if (count === 0) return 0;
      return node.type === "Inset" ? sum + 16 : sum;
    }
    case "Grid": {
      const rawEach = node.each
        ? evalCirExpr(cir, node.each.listExpr, env).value
        : null;
      const resolvedKids = node.each
        ? (Array.isArray(rawEach) ? rawEach.slice(0, CIR_MAX_LIST_ITEMS) : []).map(
            (item, index) => ({
              idx: node.each!.templateNode,
              env: { ...env, item, index } as CirEnv,
            })
          )
        : (node.children ?? []).map((idx) => ({ idx, env }));
      const kids = resolvedKids.filter((kid) => {
        const cn = cir.nodes[kid.idx];
        return Boolean(cn && cirWhen(cir, kid.env, cn));
      });
      if (kids.length === 0) return 0;
      const rawCols = Math.min(
        8,
        Math.max(1, typeof p.cols === "number" ? Math.trunc(p.cols) : 2)
      );
      let cols = env.size === "small" && rawCols > 2 ? 2 : rawCols;
      const wells = kids.some((kid) => cir.nodes[kid.idx]?.type === "Inset");
      const smallMultiRow = env.size === "small" && kids.length > 2;
      const gap =
        GAP_PX[(p.gap as string) ?? (wells ? "sm" : smallMultiRow ? "xs" : "lg")] ?? 12;
      const collected: Array<{
        value: string;
        unit: string;
        inInset: boolean;
        slotKey: string;
      }> = [];
      for (let i = 0; i < kids.length; i++) {
        collectCirGridMetrics(
          cir,
          [kids[i]!.idx],
          `est.${i}`,
          kids[i]!.env,
          false,
          collected
        );
      }
      if (tile && collected.length > 0) {
        const mw = (t: string, fs: number, tab: boolean) =>
          measureMetricDomWidth(t, fs, tab, fontRev, true);
        const minSize = figureMinSizeFor(env.size);
        const explicitXl = p.gap === "xl";
        const cg = (c: number) =>
          wells ? 8 : !explicitXl && c >= 4 ? 8 : !explicitXl && c === 3 ? 12 : 16;
        const over = (c: number) => {
          const cr = Math.max(0, (room - (c - 1) * cg(c)) / c);
          return collected.some(
            (m) =>
              figureWidth(m.value, "", minSize, mw) >
              Math.max(0, cr - (m.inInset ? 16 : 0))
          );
        };
        if (cols >= 3 && over(cols)) cols = 2;
        if (cols === 2 && over(2)) cols = 1;
      }
      const colRoom = Math.max(0, (room - (cols - 1) * gap) / cols);
      const gridCapPx =
        capPx > 0
          ? smallMultiRow
            ? Math.min(capPx, 20)
            : capPx
          : smallMultiRow
            ? 20
            : cols >= 3 || (tile && wells)
              ? 24
              : tile
                ? 36
                : 30;
      let maxH = 0;
      for (const kid of kids) {
        maxH = Math.max(
          maxH,
          estimateCirNodeMinH(
            cir,
            kid.idx,
            kid.env,
            colRoom,
            fontRev,
            depth + 1,
            gridCapPx
          )
        );
      }
      const rows = Math.ceil(kids.length / cols);
      return rows * maxH + (rows - 1) * gap;
    }
    case "Row": {
      const rawEach = node.each
        ? evalCirExpr(cir, node.each.listExpr, env).value
        : null;
      const resolvedKids = node.each
        ? (Array.isArray(rawEach) ? rawEach.slice(0, CIR_MAX_LIST_ITEMS) : []).map(
            (item, index) => ({
              idx: node.each!.templateNode,
              env: { ...env, item, index } as CirEnv,
            })
          )
        : (node.children ?? []).map((idx) => ({ idx, env }));
      let maxH = 0;
      for (const kid of resolvedKids) {
        maxH = Math.max(
          maxH,
          estimateCirNodeMinH(cir, kid.idx, kid.env, room, fontRev, depth + 1, capPx)
        );
      }
      return maxH;
    }
    case "Chart": {
      if (env.size === "small") {
        const hasTitle = Boolean(cirOptStr(cir, env, p.title));
        const multiSeries = Array.isArray(p.series) && p.series.length > 1;
        return smallChartMinHeightPx(hasTitle, multiSeries);
      }
      return 52;
    }
    case "Gauge":
      return 88;
    case "Progress":
      return 32;
    case "Kv": {
      const items = Array.isArray(p.items) ? p.items : [];
      return items.length > 0 ? Math.min(3, items.length) * 24 : 0;
    }
    case "Tabs":
      return 28 + 8 + 32;
    case "Match": {
      const target = resolveMatchCase(node.cases, env.size);
      if (target === undefined) return 0;
      const list = Array.isArray(target) ? target : [target];
      let sum = 0;
      for (let i = 0; i < list.length; i++) {
        const ch = estimateCirNodeMinH(cir, list[i]!, env, room, fontRev, depth + 1);
        if (ch > 0) sum += (sum > 0 ? 8 : 0) + ch;
      }
      return sum;
    }
    default:
      return 18;
  }
}

function estimateTileGroupMinH(
  cir: CirPayload,
  group: TilePartGroup,
  env: CirEnv,
  room: number,
  fontRev: number,
  capPx = 0
): number {
  if (group.kind === "group") {
    const h0 = estimateCirNodeMinH(
      cir,
      group.items[0].idx,
      env,
      room,
      fontRev,
      0,
      capPx
    );
    const h1 = estimateCirNodeMinH(
      cir,
      group.items[1].idx,
      env,
      room,
      fontRev,
      0,
      capPx
    );
    return h0 <= 0 || h1 <= 0 ? 0 : h0 + 4 + h1;
  }
  return estimateCirNodeMinH(cir, group.item.idx, env, room, fontRev, 0, capPx);
}

function useClipOverflow<T extends HTMLElement>(
  enabled: boolean,
  clipBodyRef: RefObject<HTMLDivElement | null> | null
) {
  const ref = useRef<T>(null);
  useLayoutEffect(() => {
    const container = ref.current;
    if (!container) return;
    const parts = Array.from(container.children) as HTMLElement[];
    const mark = () => {
      const clipEl = clipBodyRef?.current ?? container;
      const clipRect = clipEl.getBoundingClientRect();
      if (!enabled || clipRect.height <= 0) {
        for (const part of parts) {
          if (part.dataset.clipSkip !== "1") part.toggleAttribute("inert", false);
        }
        return;
      }
      const padBottom = parseFloat(getComputedStyle(clipEl).paddingBottom) || 0;
      for (const part of parts) {
        if (part.dataset.clipSkip === "1") {
          part.toggleAttribute("inert", false);
          continue;
        }
        const r = part.getBoundingClientRect();
        const partMarginBottom = parseFloat(getComputedStyle(part).marginBottom) || 0;
        const limit = clipRect.bottom - Math.max(0, padBottom + partMarginBottom) + 0.5;
        part.toggleAttribute("inert", r.height > 0 && r.bottom > limit);
      }
    };
    mark();
    if (!enabled || typeof ResizeObserver === "undefined") return;
    const sizes = new ResizeObserver(mark);
    const clipEl: HTMLElement | null = clipBodyRef?.current ?? null;
    for (const box of [
      container,
      ...(clipEl && clipEl !== container ? [clipEl] : []),
      ...parts,
    ]) {
      sizes.observe(box);
    }
    return () => sizes.disconnect();
  });
  return ref;
}

function useTileBodyClip<T extends HTMLElement>(
  wraps: boolean,
  clipOverflow: boolean,
  keepFirst = false
) {
  const ref = useRef<T>(null);
  const [hiddenCount, setHiddenCount] = useState(0);
  useLayoutEffect(() => {
    const column = ref.current;
    if (!column) return;
    const parts = Array.from(column.children) as HTMLElement[];
    const mark = () => {
      const first = parts[0]?.getBoundingClientRect();
      const colRect = column.getBoundingClientRect();
      const padBottom = parseFloat(getComputedStyle(column).paddingBottom) || 0;
      const hiddenFlags: boolean[] = [];
      for (let i = 0; i < parts.length; i++) {
        const part = parts[i]!;
        if (part.dataset.clipSkip === "1" || (keepFirst && i === 0)) {
          part.toggleAttribute("inert", false);
          hiddenFlags.push(false);
          continue;
        }
        const r = part.getBoundingClientRect();
        const wrapped =
          wraps &&
          first !== undefined &&
          first.width > 0 &&
          r.left > first.left + first.width / 2;
        const partMarginBottom = parseFloat(getComputedStyle(part).marginBottom) || 0;
        const limit = colRect.bottom - Math.max(0, padBottom + partMarginBottom) + 0.5;
        const pastBottom =
          clipOverflow && colRect.height > 0 && r.height > 0 && r.bottom > limit;
        const isHidden = wrapped || pastBottom;
        part.toggleAttribute("inert", isHidden);
        hiddenFlags.push(isHidden);
      }
      // Clean up any trailing dangling divider (`<hr>`).
      for (let i = parts.length - 1; i >= 0; i--) {
        if (!hiddenFlags[i]) {
          if (parts[i]!.tagName === "HR") {
            parts[i]!.toggleAttribute("inert", true);
            hiddenFlags[i] = true;
          } else {
            break;
          }
        }
      }
      let hidden = 0;
      for (let i = 0; i < parts.length; i++) {
        if (hiddenFlags[i] && parts[i]!.tagName !== "HR") hidden += 1;
      }
      setHiddenCount((prev) => (prev === hidden ? prev : hidden));
    };
    mark();
    if ((!wraps && !clipOverflow) || typeof ResizeObserver === "undefined") return;
    const sizes = new ResizeObserver(mark);
    for (const box of [column, ...parts]) sizes.observe(box);
    return () => sizes.disconnect();
  });
  return { ref, hiddenCount };
}

function renderTileGroupedEntries(
  props: Omit<CirNodeProps, "nodeIdx">,
  entries: readonly CirChildEntry[],
  isTile: boolean,
  skipClippingPredicate?: (idx: number) => boolean,
  keptFlags?: readonly boolean[],
  minHeights?: readonly number[]
) {
  const { cir, env } = props;
  const groups = groupTileParts(cir, entries, isTile);
  return groups.map((entry, gIdx) => {
    if (keptFlags && keptFlags[gIdx] === false) return null;
    const floorPx = env.size === "large" ? (minHeights?.[gIdx] ?? 0) : 0;
    if (entry.kind === "group") {
      const [head, block] = entry.items;
      const blockNode = cir.nodes[block.idx];
      const blockIsChart =
        blockNode?.type === "Chart" && blockNode.props?.chart !== "dots";
      const chartHasTitle =
        blockIsChart && Boolean(cirOptStr(cir, env, blockNode?.props?.title));
      const chartMultiSeries =
        blockIsChart &&
        Array.isArray(blockNode?.props?.series) &&
        blockNode.props.series.length > 1;
      const blockHoldsRows = cirHoldsList(cir, block.idx, env);
      const regular = env.size === "small";
      return (
        <div
          key={`g-${head.idx}-${block.idx}-${gIdx}`}
          data-clip-skip={blockHoldsRows ? "1" : undefined}
          className={cx(
            "flex min-w-0 flex-col gap-xs overflow-y-clip",
            blockIsChart || (regular && blockHoldsRows)
              ? "min-h-0 flex-1"
              : blockHoldsRows
                ? "min-h-0 shrink"
                : "shrink-0"
          )}
          style={
            blockIsChart
              ? {
                  minHeight: `${SUB_LINE + (GAP_PX.xs ?? 4) + smallChartMinHeightPx(chartHasTitle, chartMultiSeries)}px`,
                }
              : blockHoldsRows && floorPx > 0
                ? { minHeight: `${floorPx}px` }
                : undefined
          }
        >
          <div className="shrink-0">
            <RenderCirNode {...props} nodeIdx={head.idx} nodePath={head.path} />
          </div>
          <RenderCirNode {...props} nodeIdx={block.idx} nodePath={block.path} />
        </div>
      );
    }
    const { item } = entry;
    const skip = skipClippingPredicate?.(item.idx) ?? false;
    if (skip) {
      const regular = env.size === "small";
      const itemNode = cir.nodes[item.idx];
      const longBareList =
        env.size === "large" &&
        itemNode?.type === "List" &&
        resolveCirListEntries(cir, itemNode, env).length > 2;
      const skipStyle: React.CSSProperties | undefined =
        (floorPx > 0 && !cirIsTabsNode(cir, item.idx, env)) || longBareList
          ? {
              ...(floorPx > 0 && !cirIsTabsNode(cir, item.idx, env)
                ? { minHeight: `${floorPx}px` }
                : {}),
              ...(longBareList ? { flexShrink: 100 } : {}),
            }
          : undefined;
      return (
        <div
          key={item.path}
          data-clip-skip="1"
          className={cx(
            "flex min-w-0 flex-col",
            regular || cirIsTabsNode(cir, item.idx, env)
              ? "min-h-0 flex-1"
              : "min-h-0 shrink",
            cirFills(cir, item.idx, env) && "grow"
          )}
          style={skipStyle}
        >
          <RenderCirNode {...props} nodeIdx={item.idx} nodePath={item.path} />
        </div>
      );
    }
    return (
      <RenderCirNode
        key={item.path}
        {...props}
        nodeIdx={item.idx}
        nodePath={item.path}
      />
    );
  });
}

function CirStack(props: CirNodeProps & { node: CirNode }) {
  const { cir, node, nodeIdx, env } = props;
  const p = node.props ?? {};
  const gap = typeof p.gap === "string" ? p.gap : "md";
  const align = typeof p.align === "string" ? p.align : undefined;
  const tileClip = useContext(TileClip);
  const tile = isTileSize(env.size);
  const regular = env.size === "small";
  const clipActive = tile && tileClip !== null && !node.each;
  const ref = useClipOverflow<HTMLDivElement>(clipActive, tileClip?.bodyRef ?? null);
  const entries = clipActive
    ? cirVisibleEntries(cir, node.children ?? [], props.nodePath, env)
    : null;
  const hasHeadingPair =
    entries !== null &&
    entries.some(
      (cur, i) =>
        i + 1 < entries.length &&
        cirIsHeadingNode(cir.nodes[cur.idx]) &&
        cirIsPairedBlockNode(cir.nodes[entries[i + 1]!.idx])
    );
  const useGrouped = Boolean(entries && (regular || hasHeadingPair));
  return (
    <div
      ref={ref}
      data-stack={!align || align === "stretch" || undefined}
      className={cx(
        "flex min-w-0 flex-col",
        clipActive && CUT,
        tile && cirHoldsList(cir, nodeIdx, env) && "min-h-0 overflow-y-clip",
        cirFills(cir, nodeIdx, env) && "grow",
        GAP[gap] ?? GAP.md,
        align === "center" && "items-center",
        align === "end" && "items-end",
        align === "start" && "items-start"
      )}
    >
      {useGrouped && entries ? (
        renderTileGroupedEntries(
          props,
          entries,
          true,
          (idx) => cirHoldsList(cir, idx, env) || cirIsTabsNode(cir, idx, env)
        )
      ) : (
        <CirChildren {...props} node={node} />
      )}
    </div>
  );
}

const BRAND_SOURCE_NAMES: Record<string, readonly string[]> = {
  github: ["github"],
  jira: ["jira"],
  linear: ["linear"],
  slack: ["slack"],
  notion: ["notion"],
  figma: ["figma"],
  stripe: ["stripe"],
  google: ["google"],
  gmail: ["gmail"],
  "google-calendar": ["googlecalendar", "gcal"],
  "google-drive": ["googledrive", "drive"],
  "google-meet": ["googlemeet", "meet"],
  zoom: ["zoom"],
  "microsoft-teams": ["microsoftteams", "teams"],
  outlook: ["outlook"],
  telegram: ["telegram"],
  wechat: ["wechat", "微信"],
  feishu: ["feishu", "lark", "飞书"],
  dropbox: ["dropbox"],
  hubspot: ["hubspot"],
  monoid: ["monoid", "stillfail", "still.fail"],
};

const STATUS_ICON_REDUNDANT_BADGES: Partial<Record<ViewIcon, ReadonlySet<string>>> = {
  "git-merge": new Set(["merged", "merge"]),
  "check-circle": new Set(["done", "ready", "pass", "passed", "ok", "completed"]),
  "alert-circle": new Set(["failed", "error", "blocked", "warning"]),
};

const STATUS_REDUNDANT_BADGES: Record<ViewStatus, ReadonlySet<string>> = {
  done: new Set(["done", "completed", "passed", "pass", "ok", "ready", "merged"]),
  waiting: new Set(["waiting", "pending"]),
  active: new Set(["active", "running", "in progress"]),
  todo: new Set(["todo", "open"]),
  failed: new Set(["failed", "error", "blocked", "warning"]),
};

function isRedundantStatusMark(
  icon: ViewIcon | undefined,
  status: string | undefined
): boolean {
  if (!icon || !status) return false;
  const st = status.trim().toLowerCase();
  if ((icon === "git-merge" || icon === "check-circle") && st === "done") return true;
  if (
    icon === "alert-circle" &&
    (st === "waiting" || st === "failed" || st === "blocked")
  )
    return true;
  return false;
}

function isRedundantStatusBadge(
  badge: string | undefined,
  icon: ViewIcon | undefined,
  status: ViewStatus | undefined
): boolean {
  if (!badge) return false;
  const norm = badge.trim().toLowerCase();
  if (!norm) return false;
  if (icon && STATUS_ICON_REDUNDANT_BADGES[icon]?.has(norm)) return true;
  if (status && STATUS_REDUNDANT_BADGES[status]?.has(norm)) return true;
  return false;
}

function isRedundantBrandSource(
  icon: ViewIcon | undefined,
  source: string | undefined
): boolean {
  if (!icon || !source) return false;
  const names = BRAND_SOURCE_NAMES[icon];
  if (!names) return false;
  const norm = source
    .trim()
    .toLowerCase()
    .replace(/[\s_-]+/g, "");
  return names.includes(norm);
}

function CirSurface(props: CirNodeProps & { node: CirNode }) {
  const messages = useCommaMessages();
  const { cir, node, env, locale, timeZone } = props;
  const p = node.props ?? {};
  const s = (raw: unknown) => cirStr(cir, env, raw);
  const tile = isTileSize(env.size);
  const regular = env.size === "small";
  const compact = typeof p.density === "string" ? p.density === "compact" : tile;
  const observedAt =
    cirOptStr(cir, env, p.observedAt) ??
    (typeof cir.observedAt === "string" ? cir.observedAt : undefined);
  const observed = formatObservedAt(observedAt, locale, timeZone);
  const title =
    p.title !== undefined
      ? s(p.title)
      : cir.title && node === cir.nodes[cir.root]
        ? cir.title
        : undefined;
  const subtitle = tile || p.subtitle === undefined ? undefined : s(p.subtitle);
  const meta = regular || p.meta === undefined ? undefined : s(p.meta);
  const badge = regular || p.badge === undefined ? undefined : s(p.badge);
  const status = normalizeViewStatus(cirRawVal(cir, env, p.status));
  const rawTone = normalizeViewTone(cirRawVal(cir, env, p.tone));
  const surfacePart: { tone?: ViewTone; status?: ViewStatus } = {
    ...(rawTone ? { tone: rawTone } : {}),
    ...(status ? { status } : {}),
  };
  const tone = partTone(surfacePart);
  const surfacePeople = regular ? [] : cirPeople(cir, env, p.people);
  const people = surfacePeople.length > 0 ? surfacePeople : undefined;
  const icon = normalizeViewIcon(
    p.icon !== undefined
      ? cirRawVal(cir, env, p.icon)
      : node === cir.nodes[cir.root]
        ? cir.icon
        : undefined
  );
  const rawSource =
    p.source !== undefined
      ? s(p.source)
      : cir.source && node === cir.nodes[cir.root]
        ? cir.source
        : undefined;
  const source = isRedundantBrandSource(icon, rawSource) ? undefined : rawSource;
  const mark = icon ? (
    <ViewMark icon={icon} tone={tone} size={tile ? "tile" : "card"} />
  ) : null;
  const sided = Boolean(meta || badge || status || people);
  const shortTile = env.size === "small" || env.size === "medium";
  const tileSourceInHeader = tile && !regular && Boolean(source);
  const foot = tile
    ? Boolean(observed && env.size === "large")
    : Boolean(source || observed);
  const side = (
    <>
      {meta ? <span className="text-xs text-tertiary">{meta}</span> : null}
      {badge ? (
        <StatusBadge part={surfacePart}>{badge}</StatusBadge>
      ) : status ? (
        <StatusGlyph status={status} />
      ) : null}
      {people ? <Faces people={people} /> : null}
    </>
  );
  const kids = node.children ?? [];
  const tileEntries =
    !node.each && tile
      ? resolveSurfaceTileEntries(cir, node, props.nodePath, env)
      : null;
  const shown = tileEntries
    ? tileEntries.map((entry) => entry.idx)
    : kids.filter((idx) => {
        const child = cir.nodes[idx];
        return child && cirWhen(cir, env, child);
      });
  const mediumSplit = matchMediumMetricVisual(cir, tileEntries, env);
  const wraps =
    tile &&
    !mediumSplit &&
    !shown.some((idx) => cirHoldsList(cir, idx, env) || cirIsTabsNode(cir, idx, env));
  const cap =
    regular && shown.length > 1
      ? shown.some((idx) => {
          const child = cir.nodes[idx];
          const said = child?.props;
          if (
            child?.type === "Metric" &&
            said?.label !== undefined &&
            (said?.delta !== undefined || said?.caption !== undefined)
          ) {
            return true;
          }
          if (child?.type === "Grid") {
            if (child.each) {
              const rawEach = evalCirExpr(cir, child.each.listExpr, env).value;
              const arr = Array.isArray(rawEach)
                ? rawEach.slice(0, CIR_MAX_LIST_ITEMS)
                : [];
              let vis = 0;
              for (let i = 0; i < arr.length; i++) {
                const tn = cir.nodes[child.each.templateNode];
                if (
                  tn &&
                  cirWhen(cir, { ...env, item: arr[i], index: i } as CirEnv, tn)
                ) {
                  vis++;
                }
              }
              return vis > 2;
            }
            const vis = (child.children ?? []).filter((ci) => {
              const cn = cir.nodes[ci];
              return Boolean(cn && cirWhen(cir, env, cn));
            }).length;
            return vis > 2;
          }
          return false;
        })
        ? 20
        : shown.some((idx) => {
              const child = cir.nodes[idx];
              const said = child?.props;
              return (
                child?.type === "Metric" &&
                [said?.label, said?.delta, said?.caption].some((v) => v !== undefined)
              );
            })
          ? 30
          : 0
      : 0;
  const { ref: body } = useTileBodyClip<HTMLDivElement>(
    wraps,
    tile && !mediumSplit,
    tile
  );
  const sectionRef = useRef<HTMLElement>(null);
  const outerRoom = useContext(Room) || VIEW_ROOM[env.size];
  const [measuredRoom, setMeasuredRoom] = useState(0);
  const [measuredMaxH, setMeasuredMaxH] = useState(0);
  const droppedMapRef = useRef<Map<string, number>>(new Map());
  const [droppedRowCount, setDroppedRowCount] = useState(0);
  const reportDroppedRows = useCallback((key: string, count: number) => {
    const map = droppedMapRef.current;
    const prev = map.get(key) ?? 0;
    if (prev === count) return;
    if (count > 0) map.set(key, count);
    else map.delete(key);
    let total = 0;
    for (const v of map.values()) total += v;
    setDroppedRowCount((cur) => (cur === total ? cur : total));
  }, []);
  useLayoutEffect(() => {
    const el = body.current;
    const sec = sectionRef.current;
    if (!el) return;
    const widgetBody = tile
      ? (sec?.closest<HTMLElement>("[data-widget-body], .comma-widget-body") ?? null)
      : null;
    const read = () => {
      // `body` has `-mx-md px-md` (8px each side) in tile mode; subtract horizontal padding for inner content room.
      const padX = tile ? 16 : 0;
      const w = Math.max(0, Math.floor(el.clientWidth - padX));
      if (w > 0) setMeasuredRoom((prev) => (Math.abs(prev - w) < 0.5 ? prev : w));
      if (tile && sec) {
        let hostMaxH = 0;
        if (widgetBody) {
          const wbMax = parseFloat(getComputedStyle(widgetBody).maxHeight);
          if (Number.isFinite(wbMax) && wbMax > 0) {
            hostMaxH = wbMax;
          } else if (regular && widgetBody.clientHeight > 0) {
            hostMaxH = widgetBody.clientHeight;
          }
        }
        if (hostMaxH <= 0) {
          let cur: HTMLElement | null = sec;
          for (let hop = 0; hop <= 6 && cur; hop++) {
            const mh = parseFloat(getComputedStyle(cur).maxHeight);
            if (Number.isFinite(mh) && mh > 0) {
              hostMaxH = mh;
              break;
            }
            if ((cur.style.height || (regular && hop > 0)) && cur.clientHeight > 0) {
              hostMaxH = cur.clientHeight;
              break;
            }
            cur = cur.parentElement;
          }
        }
        if (
          hostMaxH <= 0 &&
          sec.clientHeight > 0 &&
          sec.scrollHeight > sec.clientHeight + 0.5
        ) {
          hostMaxH = sec.clientHeight;
        }
        setMeasuredMaxH((prev) => (Math.abs(prev - hostMaxH) < 0.5 ? prev : hostMaxH));
      }
    };
    read();
    if (typeof ResizeObserver === "undefined") return;
    const ro = new ResizeObserver(read);
    ro.observe(el);
    if (sec) ro.observe(sec);
    if (widgetBody) ro.observe(widgetBody);
    return () => ro.disconnect();
  }, [body, tile, regular]);
  const liveRoom = measuredRoom > 0 ? measuredRoom : outerRoom;
  const fontRev = useContext(LeadFontRev);
  const scopeLeadWidth = useMemo(() => {
    void fontRev;
    return computeCirScopeLeadWidth(
      cir,
      node,
      props.nodePath,
      env,
      props.localUi,
      liveRoom,
      false,
      tile && tileEntries ? tileEntries : null
    );
  }, [
    cir,
    node,
    props.nodePath,
    env,
    props.localUi,
    liveRoom,
    tile,
    tileEntries,
    fontRev,
  ]);
  const tileClipValue = useMemo(
    () => (tile ? { bodyRef: body, sunk: 0 } : null),
    [tile, body]
  );
  const rowsFirst = cirRowsFirst(cir, shown, env);
  const tileGroups = useMemo(
    () =>
      tile && !mediumSplit && tileEntries
        ? groupTileParts(cir, tileEntries, true)
        : null,
    [tile, mediumSplit, tileEntries, cir]
  );
  const hasTileHead = tile && Boolean(mark || title || tileSourceInHeader || sided);
  const tileBudget = useMemo(() => {
    if (!tile || !tileGroups || measuredMaxH <= 0) return null;
    const padPx = 16;
    const partGapPx = 6;
    const bodyGapPx = shortTile ? 6 : 12;
    const headH = hasTileHead
      ? (regular ? 16 : 18) +
        (tileSourceInHeader ? 2 + 14 : 0) +
        (rowsFirst ? 0 : regular ? 2 : 4) +
        partGapPx
      : 0;
    const footH = foot ? 16 + partGapPx : 0;
    const bodyMaxH = Math.max(0, measuredMaxH - padPx * 2 - headH - footH);
    const minHeights = tileGroups.map((g) =>
      estimateTileGroupMinH(cir, g, env, liveRoom, fontRev, cap)
    );
    const isDividers = tileGroups.map(
      (g) => g.kind === "single" && cir.nodes[g.item.idx]?.type === "Divider"
    );
    const moreRes = regular ? 16 : 24;
    const budget = computeVisibleBudget(
      minHeights,
      isDividers,
      bodyMaxH,
      bodyGapPx,
      moreRes
    );
    // In Large, if all top-level groups fit at their single-row minHeight,
    // recursively check whether kept multi-row Lists/Tables (including inside
    // Stack / Inset / active Match) exceed the remaining slack AND lack room
    // to fit either all their rows or a paginator. When so, reserve space for
    // `N more` once (passing 0 as moreReserve to avoid double subtraction).
    if (env.size === "large" && budget.hiddenCount === 0) {
      let usedMinH = 0;
      let keptCount = 0;
      let totalExtraH = 0;
      let neededForNoMore = 0;
      const pagerNeed = minHeights.map(() => 0);
      let pagedCount = 0;
      const rowPad = compact ? 12 : 16;
      const collectExtraRows = (idx: number, localEnv: CirEnv, depth = 0): void => {
        const targetNode = cir.nodes[idx];
        if (!targetNode || depth > 8 || !cirWhen(cir, localEnv, targetNode)) return;
        if (
          (targetNode.type === "Stack" || targetNode.type === "Inset") &&
          !targetNode.each
        ) {
          for (const c of targetNode.children ?? []) {
            collectExtraRows(c, localEnv, depth + 1);
          }
          return;
        }
        if (targetNode.type === "Match") {
          const target = resolveMatchCase(targetNode.cases, localEnv.size);
          if (target !== undefined) {
            const list = Array.isArray(target) ? target : [target];
            for (const c of list) {
              collectExtraRows(c, localEnv, depth + 1);
            }
          }
          return;
        }
        let extraH = 0;
        if (targetNode.type === "List") {
          const entries = resolveCirListEntries(cir, targetNode, localEnv);
          if (entries.length > 1) {
            for (let j = 1; j < entries.length; j++) {
              const sub = entries[j]!.itemNode.props?.subtitle;
              const hasSub =
                sub !== undefined &&
                cirStr(cir, entries[j]!.itemEnv, sub).trim() !== "";
              extraH += ROW_LINE + rowPad + (hasSub ? SUB_LINE : 0) + 1;
            }
          }
        } else if (targetNode.type === "Table") {
          const rows = Array.isArray(targetNode.props?.rows)
            ? targetNode.props.rows
            : [];
          if (rows.length > 1) {
            extraH = (rows.length - 1) * 34;
          }
        }
        if (extraH > 0) {
          totalExtraH += extraH;
          // CirTable hides its 28px header when tight, so at minH = 28 + 34 = 62px
          // it already fits row0 + CardPaginator (34 + 28 = 62px) without emitting `N more`.
          const pagNeed =
            targetNode.type === "Table"
              ? Math.max(0, CARD_PAGINATOR_HEIGHT - 28)
              : CARD_PAGINATOR_HEIGHT;
          neededForNoMore += Math.min(extraH, pagNeed);
          pagedCount += 1;
        }
      };
      for (let i = 0; i < tileGroups.length; i++) {
        if (!budget.keptFlags[i]) continue;
        if (keptCount > 0) usedMinH += bodyGapPx;
        usedMinH += minHeights[i] ?? 0;
        keptCount += 1;
        const g = tileGroups[i]!;
        const targetIdx = g.kind === "group" ? g.items[1].idx : g.item.idx;
        const before = neededForNoMore;
        pagedCount = 0;
        collectExtraRows(targetIdx, env, 0);
        // One floor cannot be split between two lists of the same group.
        if (pagedCount === 1) pagerNeed[i] = neededForNoMore - before;
      }
      const slack = bodyMaxH - usedMinH;
      if (totalExtraH > 0 && totalExtraH > slack && slack < neededForNoMore) {
        const reBudget = computeVisibleBudget(
          minHeights,
          isDividers,
          Math.max(0, bodyMaxH - moreRes - bodyGapPx),
          bodyGapPx,
          0
        );
        return { ...reBudget, minHeights };
      }
      // No `N more` planned: every list was promised its paginator, so hold that room.
      return {
        ...budget,
        minHeights: minHeights.map((h, i) => h + (pagerNeed[i] ?? 0)),
      };
    }
    return { ...budget, minHeights };
  }, [
    tile,
    tileGroups,
    measuredMaxH,
    shortTile,
    hasTileHead,
    regular,
    tileSourceInHeader,
    rowsFirst,
    foot,
    cir,
    env,
    liveRoom,
    fontRev,
    cap,
    compact,
  ]);
  const plannedHiddenCount = tileBudget?.hiddenCount ?? 0;
  const totalHiddenCount = plannedHiddenCount + droppedRowCount;
  const useBudgetedRender = Boolean(
    tile &&
    tileEntries &&
    tileGroups &&
    (regular ||
      (measuredMaxH > 0 &&
        (plannedHiddenCount > 0 ||
          Boolean(tileBudget?.keptFlags.some((k) => !k)) ||
          tileGroups.some(
            (g) =>
              g.kind === "group" ||
              (env.size === "large" && cirHoldsList(cir, g.item.idx, env))
          ))))
  );
  return (
    <section
      ref={sectionRef}
      className={cx(
        "flex min-w-0 flex-col border-[0.5px] border-primary bg-popup-secondary shadow-xs dark:inset-shadow-[0_0.5px_0_color-mix(in_srgb,var(--color-text-primary)_6%,transparent)]",
        tile
          ? cx(
              "min-h-0 gap-sm overflow-clip rounded-3xl p-[calc(var(--spacing-xl)-1px)]",
              regular ? "flex-1" : "flex-auto"
            )
          : compact
            ? "gap-lg rounded-4xl p-xl"
            : "gap-xl rounded-4xl p-2xl"
      )}
      aria-label={title}
    >
      {tile && (mark || title || tileSourceInHeader || sided) ? (
        <header
          className={cx(
            "flex shrink-0 flex-col gap-xxs",
            !rowsFirst && (regular ? "mb-xxs" : "mb-xs")
          )}
        >
          {/* (one line high whatever stands in it: a badge or a face reaches 1 px past it) */}
          <div className={cx("flex items-center gap-md", regular ? "h-4" : "h-4.5")}>
            {mark ? <span className="flex shrink-0 [&_svg]:size-4">{mark}</span> : null}
            {title ? (
              <h3
                className={cx(
                  "m-0 min-w-0 truncate font-semibold",
                  regular
                    ? "text-xs text-secondary"
                    : "text-[13px] leading-[18px] tracking-[-0.01em] text-primary"
                )}
              >
                {title}
              </h3>
            ) : null}
            {sided ? (
              <div className="flex shrink-0 items-center gap-sm">{side}</div>
            ) : null}
          </div>
          {tileSourceInHeader ? (
            <p
              className={cx(
                "m-0 truncate text-[11px] leading-[14px] text-tertiary",
                mark && "pl-6"
              )}
            >
              {source}
            </p>
          ) : null}
        </header>
      ) : null}
      {!tile && (mark || title || subtitle || sided) ? (
        <header className="flex shrink-0 items-start justify-between gap-md">
          <div className="flex min-w-0 gap-md">
            {mark ? (
              <span className="flex h-(--text-title-3--line-height) shrink-0 items-center [&_svg]:size-5">
                {mark}
              </span>
            ) : null}
            <div className="flex min-w-0 flex-col gap-xxs">
              {title ? (
                <h3 className="m-0 text-title-3 font-semibold tracking-tight text-primary">
                  {title}
                </h3>
              ) : null}
              {subtitle ? (
                <p className="m-0 text-sm text-tertiary">{subtitle}</p>
              ) : null}
            </div>
          </div>
          {sided ? (
            <div className="flex h-(--text-title-3--line-height) shrink-0 items-center gap-sm">
              {side}
            </div>
          ) : null}
        </header>
      ) : null}
      <div
        ref={body}
        className={cx(
          "flex min-w-0 flex-col",
          WELLS_OUT,
          tile
            ? cx(
                "-mx-md min-h-0 overflow-clip px-md",
                regular ? "flex-1" : "flex-auto",
                CUT,
                shortTile ? "gap-sm" : "gap-lg",
                !foot && "-mb-md pb-md [&>[data-well]:last-child]:-mb-md",
                wraps && "flex-wrap content-start gap-x-xl *:w-full"
              )
            : compact
              ? "gap-lg"
              : "gap-xl",
          // The square sets its last part at its foot; a wider tile stacks its parts
          // from the head, and what room is left goes to a drawing or stays under them.
          regular && (shown.length < 2 ? "justify-end-safe" : "justify-between")
        )}
      >
        <Compact.Provider value={compact}>
          <Room.Provider value={liveRoom}>
            <FigureCap.Provider value={cap}>
              <TileClip.Provider value={tileClipValue}>
                <TileDroppedRows.Provider value={tile ? reportDroppedRows : null}>
                  <LeadRail.Provider value={scopeLeadWidth}>
                    {mediumSplit ? (
                      (() => {
                        const splitGap = 16;
                        const leftRoom = Math.floor((liveRoom - splitGap) * 0.46);
                        const rightRoom = Math.floor((liveRoom - splitGap) * 0.54);
                        const leftNode = cir.nodes[mediumSplit.left.idx];
                        const leftLead = leftNode
                          ? computeCirScopeLeadWidth(
                              cir,
                              leftNode,
                              mediumSplit.left.path,
                              env,
                              props.localUi,
                              leftRoom,
                              true
                            )
                          : 0;
                        const rightLead = clampLeadWidth(
                          Math.max(
                            0,
                            ...mediumSplit.right.map((entry) => {
                              const n = cir.nodes[entry.idx];
                              return n
                                ? computeCirScopeLeadWidth(
                                    cir,
                                    n,
                                    entry.path,
                                    env,
                                    props.localUi,
                                    rightRoom,
                                    true
                                  )
                                : 0;
                            })
                          ),
                          env.size,
                          rightRoom
                        );
                        const rightIsGauge =
                          mediumSplit.right.length === 1 &&
                          cir.nodes[mediumSplit.right[0]!.idx]?.type === "Gauge";
                        return (
                          <div className="flex min-h-[88px] min-w-0 flex-auto flex-row items-stretch gap-xl">
                            <div className="flex min-w-0 max-w-[48%] shrink-0 flex-col justify-center">
                              <Room.Provider value={leftRoom}>
                                <LeadRail.Provider value={leftLead}>
                                  <RenderCirNode
                                    {...props}
                                    nodeIdx={mediumSplit.left.idx}
                                    nodePath={mediumSplit.left.path}
                                  />
                                </LeadRail.Provider>
                              </Room.Provider>
                            </div>
                            <div
                              className={cx(
                                "flex min-h-[88px] min-w-0 flex-1 flex-col gap-xs",
                                rightIsGauge && "items-center justify-center"
                              )}
                            >
                              <Room.Provider value={rightRoom}>
                                <LeadRail.Provider value={rightLead}>
                                  <MediumSideVisual.Provider value={true}>
                                    {mediumSplit.right.map((entry, idx) => (
                                      <RenderCirNode
                                        key={`${entry.idx}-${idx}`}
                                        {...props}
                                        nodeIdx={entry.idx}
                                        nodePath={entry.path}
                                      />
                                    ))}
                                  </MediumSideVisual.Provider>
                                </LeadRail.Provider>
                              </Room.Provider>
                            </div>
                          </div>
                        );
                      })()
                    ) : useBudgetedRender && tileEntries ? (
                      <>
                        {renderTileGroupedEntries(
                          props,
                          tileEntries,
                          true,
                          (idx) =>
                            cirHoldsList(cir, idx, env) || cirIsTabsNode(cir, idx, env),
                          tileBudget?.keptFlags,
                          tileBudget?.minHeights
                        )}
                        {totalHiddenCount > 0 ? (
                          props.onExpand ? (
                            <button
                              type="button"
                              onClick={props.onExpand}
                              className={cx(
                                "-ml-sm shrink-0 self-start rounded-sm px-sm text-left font-medium text-tertiary transition-colors hover:bg-[color-mix(in_srgb,var(--color-text-primary)_5%,transparent)]",
                                regular
                                  ? cx(
                                      "-mt-sm py-0 text-[11px] leading-[14px]",
                                      !foot && "-mb-md"
                                    )
                                  : "py-xxs text-xs"
                              )}
                            >
                              {messages.home_running_more({
                                count: String(totalHiddenCount),
                              })}
                            </button>
                          ) : (
                            <span
                              className={cx(
                                "shrink-0 self-start font-medium text-tertiary",
                                regular
                                  ? cx(
                                      "-mt-sm py-0 text-[11px] leading-[14px]",
                                      !foot && "-mb-md"
                                    )
                                  : "text-xs"
                              )}
                            >
                              {messages.home_running_more({
                                count: String(totalHiddenCount),
                              })}
                            </span>
                          )
                        ) : null}
                      </>
                    ) : (
                      <>
                        <CirChildren {...props} node={node} />
                        {tile && !mediumSplit && totalHiddenCount > 0 ? (
                          props.onExpand ? (
                            <button
                              type="button"
                              onClick={props.onExpand}
                              className={cx(
                                "-ml-sm shrink-0 self-start rounded-sm px-sm text-left font-medium text-tertiary transition-colors hover:bg-[color-mix(in_srgb,var(--color-text-primary)_5%,transparent)]",
                                regular
                                  ? cx(
                                      "-mt-sm py-0 text-[11px] leading-[14px]",
                                      !foot && "-mb-md"
                                    )
                                  : "py-xxs text-xs"
                              )}
                            >
                              {messages.home_running_more({
                                count: String(totalHiddenCount),
                              })}
                            </button>
                          ) : (
                            <span
                              className={cx(
                                "shrink-0 self-start font-medium text-tertiary",
                                regular
                                  ? cx(
                                      "-mt-sm py-0 text-[11px] leading-[14px]",
                                      !foot && "-mb-md"
                                    )
                                  : "text-xs"
                              )}
                            >
                              {messages.home_running_more({
                                count: String(totalHiddenCount),
                              })}
                            </span>
                          )
                        ) : null}
                      </>
                    )}
                  </LeadRail.Provider>
                </TileDroppedRows.Provider>
              </TileClip.Provider>
            </FigureCap.Provider>
          </Room.Provider>
        </Compact.Provider>
      </div>
      {foot ? (
        <footer className="flex shrink-0 flex-wrap items-center justify-between gap-x-md gap-y-xxs text-xs text-quaternary">
          {!tile && source ? <span>{source}</span> : <span />}
          {observed ? <time dateTime={observedAt}>{observed}</time> : null}
        </footer>
      ) : null}
    </section>
  );
}

function CirInset(props: CirNodeProps & { node: CirNode }) {
  const { cir, node, nodeIdx, env } = props;
  const p = node.props ?? {};
  const compact = useContext(Compact);
  const cap = useContext(FigureCap) || (isTileSize(env.size) ? 24 : 0);
  const room = useContext(Room) - 16;
  const yields = isTileSize(env.size) && cirHoldsList(cir, nodeIdx, env);
  const kids = node.children ?? [];
  const rows = kids.length === 1 && cir.nodes[kids[0]!]?.type === "List";
  return (
    <div
      data-well
      className={cx(
        "flex min-w-0 flex-col rounded-xl bg-[color-mix(in_srgb,var(--color-text-primary)_5%,transparent)] px-md",
        yields ? "min-h-0 flex-1 overflow-y-clip" : "[&>:only-child]:flex-1",
        rows ? (compact ? "py-xxs" : "py-xs") : compact ? "py-md" : "py-lg",
        GAP[(p.gap as string) ?? "sm"]
      )}
    >
      <FigureCap.Provider value={cap}>
        <Room.Provider value={room}>
          <TileClip.Provider value={null}>
            <MediumSideVisual.Provider value={false}>
              <CirChildren {...props} node={node} />
            </MediumSideVisual.Provider>
          </TileClip.Provider>
        </Room.Provider>
      </FigureCap.Provider>
    </div>
  );
}

function useSince(locale: string, timeZone: string | undefined, nowMs: number) {
  const messages = useCommaMessages();
  return (iso: string | undefined): string | undefined => {
    const ms = iso ? Date.parse(iso) : Number.NaN;
    if (!Number.isFinite(ms)) return undefined;
    const seconds = Math.round((nowMs - ms) / 1000);
    if (seconds <= -60) return formatObservedAt(iso, locale, timeZone);
    if (seconds < 60) return messages.inbox_time_now();
    const minutes = Math.round(seconds / 60);
    if (minutes < 60)
      return messages.inbox_time_minutes({ formattedCount: String(minutes) });
    const hours = Math.round(minutes / 60);
    if (hours < 24) return messages.inbox_time_hours({ formattedCount: String(hours) });
    return messages.inbox_time_days({
      formattedCount: String(Math.round(hours / 24)),
    });
  };
}

const spanStart = (lead: string) =>
  /^(\d{1,2}:\d{2})\s*[-–—~～至]/.exec(lead)?.[1] ?? lead;

/** `size-6` buttons under `pt-xs`. */
const CARD_PAGINATOR_HEIGHT = 28;

/** What a 0.5 px rule takes in layout: a whole pixel where the screen has no half ones. */
const hairline = () =>
  typeof window === "undefined" || window.devicePixelRatio < 2 ? 1 : 0.5;

/** `text-sm`, `text-xs`: the lines a tile's rows are measured by. */
const ROW_LINE = 20;
const SUB_LINE = 18;

function computeHeightPages(
  rowHeights: number[],
  availH: number,
  paginatorH: number
): Array<[number, number]> {
  if (rowHeights.length === 0) return [[0, 0]];
  let totalH = 0;
  for (let i = 0; i < rowHeights.length; i++) totalH += rowHeights[i]!;
  if (totalH <= availH + 0.5) return [[0, rowHeights.length]];
  const budget = Math.max(rowHeights[0]!, availH - paginatorH);
  const pages: Array<[number, number]> = [];
  let start = 0;
  while (start < rowHeights.length) {
    let end = start;
    let used = 0;
    while (end < rowHeights.length) {
      const h = rowHeights[end]!;
      if (end > start && used + h > budget + 0.5) break;
      used += h;
      end++;
    }
    pages.push([start, end]);
    start = end;
  }
  return pages;
}

function useAvailHeight(
  ref: React.RefObject<HTMLDivElement | null>,
  enabled: boolean,
  measureKey?: unknown
): number {
  const [availH, setAvailH] = useState(0);
  useLayoutEffect(() => {
    if (!enabled) return;
    const el = ref.current;
    if (!el) return;
    const measure = () => {
      const h = el.clientHeight;
      setAvailH((prev) => (Math.abs(prev - h) > 0.5 ? h : prev));
    };
    measure();
    if (typeof ResizeObserver === "undefined") return;
    const ro = new ResizeObserver(measure);
    ro.observe(el);
    return () => ro.disconnect();
  }, [enabled, ref, measureKey]);
  return availH;
}

/** What leads a row: a face (`size-5`), a glyph (`size-4`), or a dot with its margins. */
const LEAD_WIDTH = { face: 20, icon: 16, status: 16, dot: 10 } as const;
const LEAD_SLOT: Record<number, string> = {
  20: "min-w-5",
  16: "min-w-4",
  10: "min-w-2.5",
};

function listPageSize(size: ViewSize, hasSubtitles: boolean): number {
  switch (size) {
    case "large":
      return hasSubtitles ? 4 : 8;
    case "chat":
      return 5;
    default:
      return 6;
  }
}

function tablePageSize(size: ViewSize): number {
  switch (size) {
    case "large":
      return 4;
    case "chat":
      return 6;
    default:
      return 6;
  }
}

/** Compact local-only bottom paginator (`‹ 1 / N ›`) shown automatically when a list or table overflows card height. */
function CardPaginator({
  page,
  totalPages,
  onPageChange,
  className,
}: {
  page: number;
  totalPages: number;
  onPageChange: (next: number) => void;
  className?: string | undefined;
}) {
  const messages = useCommaMessages();
  if (totalPages <= 1) return null;
  const prevDisabled = page <= 0;
  const nextDisabled = page >= totalPages - 1;
  const btnCls =
    "inline-flex size-6 items-center justify-center rounded-full border-0 bg-transparent p-0 text-secondary transition-colors enabled:cursor-pointer enabled:hover:bg-[color-mix(in_srgb,var(--color-text-primary)_6%,transparent)] enabled:hover:text-primary disabled:cursor-default disabled:opacity-35";
  return (
    <nav
      aria-label={messages.ui_pagination()}
      data-card-paginator
      className={cx(
        "flex shrink-0 items-center justify-center gap-xs pt-xs",
        className
      )}
    >
      <button
        type="button"
        aria-label={messages.ui_previous_page()}
        disabled={prevDisabled}
        onClick={() => {
          if (!prevDisabled) onPageChange(page - 1);
        }}
        className={btnCls}
      >
        <ChevronLeftSmallIcon className="size-3.5" aria-hidden />
      </button>
      <span className="min-w-10 text-center text-xs font-medium text-tertiary tabular-nums">
        {page + 1} / {totalPages}
      </span>
      <button
        type="button"
        aria-label={messages.compute_next_page()}
        disabled={nextDisabled}
        onClick={() => {
          if (!nextDisabled) onPageChange(page + 1);
        }}
        className={btnCls}
      >
        <ChevronRightSmallIcon className="size-3.5" aria-hidden />
      </button>
    </nav>
  );
}

function CirList(props: CirNodeProps & { node: CirNode }) {
  const { cir, node, nodePath, env, locale, timeZone, localUi, onSetLocalUi } = props;
  const p = node.props ?? {};
  const marker = p.marker as "dot" | "bar" | "number" | undefined;
  const compact = useContext(Compact);
  const room = useContext(Room) || VIEW_ROOM[env.size];
  const scopeLeadWidth = useContext(LeadRail);
  const since = useSince(locale, timeZone, env.now);

  const entries = resolveCirListEntries(cir, node, env);
  const listRawLeadWidth = measureListEntriesLeadWidth(cir, entries, env.size);
  const resolvedLeadWidth =
    listRawLeadWidth <= 0
      ? 0
      : scopeLeadWidth !== null && scopeLeadWidth > 0
        ? scopeLeadWidth
        : clampLeadWidth(listRawLeadWidth, env.size, room);

  const resolvedSubs = entries.map(({ itemNode, itemEnv }) => {
    const rawSub = itemNode.props?.subtitle;
    if (rawSub === undefined) return "";
    return cirStr(cir, itemEnv, rawSub).trim();
  });
  const hasSubtitles = resolvedSubs.some((sub) => sub.length > 0);
  const isLargeTile = env.size === "large";
  const canPaginate = isLargeTile || env.size === "chat";
  const wrapRef = useRef<HTMLDivElement>(null);
  const availH = useAvailHeight(wrapRef, isLargeTile && entries.length > 1, localUi);

  // As the rows are laid out: a line or two, `py-sm` (`py-md` where not compact) and the rule over each but the first.
  const rule = hairline();
  const rowPad = compact ? 12 : 16;
  const rowHeights = resolvedSubs.map(
    (sub, i) => ROW_LINE + rowPad + (sub.length > 0 ? SUB_LINE : 0) + (i > 0 ? rule : 0)
  );
  const naturalH = rowHeights.reduce((sum, h) => sum + h, 0);

  const tightLargeNoPaginator =
    isLargeTile &&
    availH > 0 &&
    entries.length > 1 &&
    naturalH > availH + 0.5 &&
    availH + 0.5 < (rowHeights[0] ?? 0) + CARD_PAGINATOR_HEIGHT;
  const fallbackPageSize = listPageSize(env.size, hasSubtitles);
  const pages: Array<[number, number]> = (() => {
    if (!canPaginate || entries.length <= 1) return [[0, entries.length]];
    if (tightLargeNoPaginator) {
      let used = 0;
      let fit = 0;
      for (let i = 0; i < rowHeights.length; i++) {
        const h = rowHeights[i]!;
        if (used + h > availH + 0.5) break;
        used += h;
        fit += 1;
      }
      return [[0, fit]];
    }
    if (isLargeTile && availH > 0) {
      return computeHeightPages(rowHeights, availH, CARD_PAGINATOR_HEIGHT);
    }
    const out: Array<[number, number]> = [];
    for (let start = 0; start < entries.length; start += fallbackPageSize) {
      out.push([start, Math.min(entries.length, start + fallbackPageSize)]);
    }
    return out.length > 0 ? out : [[0, 0]];
  })();

  const totalPages = pages.length;
  const pageKey = `${nodePath}.page`;
  const rawPage = Number(localUi[pageKey] ?? "0");
  const pageIdx = Math.min(
    totalPages - 1,
    Math.max(0, Number.isFinite(rawPage) ? Math.trunc(rawPage) : 0)
  );
  const [pageStart, pageEnd] = pages[pageIdx] ?? [0, entries.length];
  const visibleEntries =
    totalPages > 1 || pageEnd < entries.length
      ? entries.slice(pageStart, pageEnd)
      : entries;

  // Regular 1×1 square tiles keep whole-row drop (`useCut`); large paginated tiles never hide rows via `useCut`.
  const yields =
    (env.size === "small" || env.size === "medium") && visibleEntries.length > 1;
  const { ref: rowsRef, hiddenCount: listHiddenCount } =
    useTileBodyClip<HTMLUListElement>(yields, false);
  const reportDroppedRows = useContext(TileDroppedRows);
  const tightDroppedCount = tightLargeNoPaginator
    ? Math.max(0, entries.length - (pageEnd - pageStart))
    : 0;
  useEffect(() => {
    if (!reportDroppedRows) return;
    reportDroppedRows(nodePath, yields ? listHiddenCount : tightDroppedCount);
    return () => {
      reportDroppedRows(nodePath, 0);
    };
  }, [reportDroppedRows, nodePath, yields, listHiddenCount, tightDroppedCount]);

  // One column for what leads the rows, as wide as the widest of them, so every title starts on one line.
  const leadWidth = Math.max(
    0,
    ...entries.map(({ itemNode, itemEnv }) => {
      const ip = itemNode.props ?? {};
      const icon = normalizeViewIcon(cirRawVal(cir, itemEnv, ip.icon));
      const status = normalizeViewStatus(cirRawVal(cir, itemEnv, ip.status));
      const tone = normalizeViewTone(cirRawVal(cir, itemEnv, ip.tone));
      const people = cirPeople(cir, itemEnv, ip.people);
      const { lead } = rowMarks(
        {
          ...(icon ? { icon } : {}),
          ...(status ? { status } : {}),
          ...(tone ? { tone } : {}),
          ...(people.length > 0 ? { people } : {}),
        },
        marker
      );
      return lead ? LEAD_WIDTH[lead] : 0;
    })
  );
  const leadSlot = LEAD_SLOT[leadWidth];

  const listEl = (
    <ul
      ref={rowsRef}
      className={cx(
        "-mx-sm my-0 flex min-w-0 list-none flex-col p-0",
        yields ? cx("min-h-0 flex-wrap content-start overflow-clip", CUT) : "shrink-0"
      )}
    >
      {visibleEntries.map(({ itemNode, itemEnv }, localIdx) => {
        const idx = pageStart + localIdx;
        const ip = itemNode.props ?? {};
        const s = (raw: unknown) => cirStr(cir, itemEnv, raw);
        const resolvedIcon = normalizeViewIcon(cirRawVal(cir, itemEnv, ip.icon));
        const resolvedStatus = normalizeViewStatus(cirRawVal(cir, itemEnv, ip.status));
        const resolvedTone = normalizeViewTone(cirRawVal(cir, itemEnv, ip.tone));
        const resolvedPeople = cirPeople(cir, itemEnv, ip.people);
        const resolvedAt = cirOptStr(cir, itemEnv, ip.at);
        const item: ViewListItem = {
          title: s(ip.title),
          ...(ip.subtitle !== undefined ? { subtitle: s(ip.subtitle) } : {}),
          ...(ip.lead !== undefined ? { lead: s(ip.lead) } : {}),
          ...(resolvedIcon ? { icon: resolvedIcon } : {}),
          ...(resolvedStatus ? { status: resolvedStatus } : {}),
          ...(resolvedPeople.length > 0 ? { people: resolvedPeople } : {}),
          ...(resolvedTone ? { tone: resolvedTone } : {}),
          ...(ip.meta !== undefined ? { meta: s(ip.meta) } : {}),
          ...(resolvedAt ? { at: resolvedAt } : {}),
          ...(ip.badge !== undefined ? { badge: s(ip.badge) } : {}),
        };
        const tone = partTone(item);
        const people = item.people ?? [];
        const { lead, numbered, endStatus, ...marks } = rowMarks(item, marker);
        const square = env.size === "small";
        const endFaces = marks.endFaces && !(square && item.lead);
        const end = item.meta ?? since(item.at);
        const hasPress = cirShowsHandler(
          cir,
          itemNode.onPress,
          env.size,
          props.onExpand,
          props.onRefresh
        );
        const shape = cx(
          "flex min-w-0 items-start gap-md px-sm text-left",
          env.size === "small" || env.size === "medium"
            ? "py-xs"
            : compact
              ? "py-sm"
              : "py-md"
        );
        const content = (
          <>
            {numbered ? (
              <span
                aria-hidden
                className="flex size-5 shrink-0 items-center justify-center rounded-full bg-[color-mix(in_srgb,var(--color-text-primary)_7%,transparent)] text-micro font-medium text-secondary tabular-nums"
              >
                {idx + 1}
              </span>
            ) : null}
            {resolvedLeadWidth > 0 ? (
              <span
                data-cir-lead-slot=""
                className="flex h-(--text-sm--line-height) shrink-0 items-center text-xs text-tertiary tabular-nums"
                style={{ width: `${resolvedLeadWidth}px` }}
              >
                {item.lead ? (
                  <span className="min-w-0 truncate">
                    {square ? spanStart(item.lead) : item.lead}
                  </span>
                ) : null}
              </span>
            ) : null}
            {marker === "bar" ? (
              <span
                aria-hidden
                data-cir-bar=""
                className="w-[3px] shrink-0 self-stretch rounded-full"
                style={{
                  background: tone && tone !== "neutral" ? SVG_INK[tone] : ink(20),
                }}
              />
            ) : null}
            {!lead && leadSlot && !numbered ? (
              <span aria-hidden className={cx("shrink-0", leadSlot)} />
            ) : null}
            {lead ? (
              <span
                className={cx(
                  "flex h-(--text-sm--line-height) shrink-0 items-center justify-center [&_svg]:size-4",
                  leadSlot
                )}
              >
                {lead === "icon" ? (
                  <ViewMark icon={item.icon!} tone={tone} />
                ) : lead === "status" ? (
                  <StatusGlyph status={item.status!} />
                ) : lead === "face" ? (
                  <Faces people={people} />
                ) : (
                  <span
                    aria-hidden
                    className={cx(
                      "mx-xxs size-1.5 rounded-full bg-current",
                      ICON_INK[tone ?? "neutral"]
                    )}
                  />
                )}
              </span>
            ) : null}
            <span className="flex min-w-0 flex-1 flex-col">
              <span
                className={cx(
                  "text-sm break-words text-primary",
                  marker === "number" && !item.subtitle ? undefined : "font-medium",
                  compact && "line-clamp-1"
                )}
              >
                {item.title}
              </span>
              {item.subtitle ? (
                <span
                  className={cx(
                    "text-xs text-tertiary",
                    compact ? "truncate" : "break-words"
                  )}
                >
                  {item.subtitle}
                </span>
              ) : null}
            </span>
            {(() => {
              const itemIcon = normalizeViewIcon(item.icon);
              const showStatus =
                endStatus && !isRedundantStatusMark(itemIcon, item.status);
              const showBadge =
                item.badge && !isRedundantStatusBadge(item.badge, itemIcon, item.status)
                  ? item.badge
                  : undefined;
              if (!end && !showBadge && !showStatus && !endFaces) return null;
              return (
                <span className="flex h-(--text-sm--line-height) shrink-0 items-center gap-sm text-xs text-tertiary">
                  {end}
                  {endFaces ? <Faces people={people} /> : null}
                  {showBadge ? (
                    <StatusBadge part={showStatus ? item : { tone: tone ?? "neutral" }}>
                      {showBadge}
                    </StatusBadge>
                  ) : showStatus ? (
                    <StatusGlyph status={item.status!} />
                  ) : null}
                </span>
              );
            })()}
          </>
        );
        return (
          <li key={idx} className="w-full min-w-0 shrink-0">
            {localIdx > 0 ? (
              <div className={cx("mx-sm border-t-[0.5px]", RULE)} />
            ) : null}
            {hasPress ? (
              <button
                type="button"
                onClick={() =>
                  invokeCirHandler(itemNode.onPress, { ...props, env: itemEnv })
                }
                className={cx(
                  shape,
                  "w-full cursor-pointer rounded-sm border-0 bg-transparent hover:bg-[color-mix(in_srgb,var(--color-text-primary)_5%,transparent)]"
                )}
              >
                {content}
              </button>
            ) : (
              <div className={shape}>{content}</div>
            )}
          </li>
        );
      })}
    </ul>
  );

  if (totalPages <= 1 && !isLargeTile) return listEl;

  const flexBox = isLargeTile && entries.length > 1;
  const minH = flexBox ? Math.min(naturalH, rowHeights[0] ?? 0) : undefined;
  const pagFloor = (rowHeights[0] ?? 0) + CARD_PAGINATOR_HEIGHT;
  const shrinkWeight =
    naturalH > pagFloor + 8 ? 100 * Math.max(1, (naturalH - pagFloor) / 100) : 1;
  return (
    <div
      ref={wrapRef}
      className={cx(
        "flex min-w-0 flex-col",
        flexBox ? "grow-0 overflow-hidden" : "shrink-0"
      )}
      style={
        flexBox
          ? {
              flexBasis: `${naturalH}px`,
              minHeight: `${minH}px`,
              flexShrink: shrinkWeight,
            }
          : undefined
      }
    >
      {listEl}
      {totalPages > 1 ? (
        <CardPaginator
          page={pageIdx}
          totalPages={totalPages}
          className={isLargeTile ? "mt-auto" : undefined}
          onPageChange={(next) => onSetLocalUi(pageKey, String(next))}
        />
      ) : null}
    </div>
  );
}

/** An `Item` with no `List` around it is a list of one. */
function CirStandaloneItem(props: CirNodeProps) {
  const list = { type: "List", props: {}, children: [props.nodeIdx] } as CirNode;
  return <CirList {...props} node={list} />;
}

function cellText(cell: ViewTableCell): string {
  if (cell === null) return "—";
  if (typeof cell === "object") return cell.text;
  if (typeof cell === "number") return formatFiniteNumber(cell);
  if (typeof cell === "boolean") return String(cell);
  return cell;
}

const NUMERIC_CELL = /^[-+−]?[$€£¥]?\d[\d,. \u00A0\u202F]*(%|[a-zA-Z°]{0,4})$/;

const alignClass = (a: string) =>
  a === "right" ? "text-right" : a === "center" ? "text-center" : "text-left";

const justifyClass = (a: string | undefined) =>
  a === "right" ? "justify-end" : a === "center" ? "justify-center" : undefined;

function isTableColumnNumeric(
  rows: ReadonlyArray<ReadonlyArray<ViewTableCell>>,
  col: number,
  givenAlign: "left" | "center" | "right" | undefined
): boolean {
  if (givenAlign === "right") return true;
  if (rows.length === 0) return false;
  let sawValue = false;
  for (const row of rows) {
    const cell = row[col];
    if (cell === undefined || cell === null) continue;
    const raw = typeof cell === "object" ? cell.text : cell;
    if (typeof raw === "string") {
      const t = raw.trim();
      if (t === "" || t === "—" || t === "-") continue;
      if (!NUMERIC_CELL.test(t)) return false;
      sawValue = true;
    } else if (typeof raw === "number") {
      sawValue = true;
    } else {
      return false;
    }
  }
  return sawValue;
}

function isTableColumnStatus(
  rows: ReadonlyArray<ReadonlyArray<ViewTableCell>>,
  col: number,
  givenAlign: "left" | "center" | "right" | undefined
): boolean {
  if (givenAlign === "center") return true;
  for (const row of rows) {
    const cell = row[col];
    if (cell !== null && typeof cell === "object") {
      if (cell.badge || (cell.tone && cell.tone !== "neutral")) return true;
    }
  }
  return false;
}

function selectTableColumns(
  columns: readonly string[],
  rows: ReadonlyArray<ReadonlyArray<ViewTableCell>>,
  givenAlign: ReadonlyArray<"left" | "center" | "right"> | undefined,
  size: ViewSize
): { indices: number[]; secondaryPriority: "numeric" | "status" | "text" } {
  const n = columns.length;
  if (size !== "small" || n <= 2) {
    const secondaryPriority =
      n === 2
        ? isTableColumnNumeric(rows, 1, givenAlign?.[1])
          ? "numeric"
          : isTableColumnStatus(rows, 1, givenAlign?.[1])
            ? "status"
            : "text"
        : "text";
    return { indices: columns.map((_, i) => i), secondaryPriority };
  }
  for (let col = 1; col < n; col++) {
    if (isTableColumnNumeric(rows, col, givenAlign?.[col])) {
      return { indices: [0, col], secondaryPriority: "numeric" };
    }
  }
  for (let col = 1; col < n; col++) {
    if (isTableColumnStatus(rows, col, givenAlign?.[col])) {
      return { indices: [0, col], secondaryPriority: "status" };
    }
  }
  return { indices: [0, 1], secondaryPriority: "text" };
}

function DeclarativeTable({
  node,
  size = "chat",
  page = 0,
  onPageChange,
}: {
  node: Extract<ViewNode, { type: "table" }>;
  size?: ViewSize;
  page?: number;
  onPageChange?: (next: number) => void;
}) {
  const align = node.columns.map((_, col) => {
    const given = node.align?.[col];
    if (given) return given;
    if (col === 0 || node.rows.length === 0) return "left";
    return isTableColumnNumeric(node.rows, col, given) ? "right" : "left";
  });
  const { indices: visibleCols, secondaryPriority } = selectTableColumns(
    node.columns,
    node.rows,
    node.align,
    size
  );
  const smallTwoCol = size === "small" && visibleCols.length === 2;
  const preserveSecondary = smallTwoCol && secondaryPriority !== "text";
  const room = useContext(Room) || VIEW_ROOM[size];
  const secondaryMaxW = Math.max(0, room - (GAP_PX.md ?? 8) - 28);
  const tile = isTileSize(size);
  const isLargeTile = size === "large";
  const canPaginate = Boolean(onPageChange) && (isLargeTile || size === "chat");
  const wrapRef = useRef<HTMLDivElement>(null);
  const availH = useAvailHeight(wrapRef, tile && node.rows.length > 0);
  const rule = hairline();
  // `py-sm` round a line, and the rule over it (the head's own for the first).
  const rowHeights = node.rows.map(() => ROW_LINE + 12 + rule);
  const headH = SUB_LINE + 6;
  const naturalH = headH + rowHeights.reduce((sum, h) => sum + h, 0);

  const tightLargeNoPaginator =
    isLargeTile &&
    availH > 0 &&
    node.rows.length > 1 &&
    naturalH > availH + 0.5 &&
    availH + 0.5 < (rowHeights[0] ?? 0) + CARD_PAGINATOR_HEIGHT;
  const hideHeader = tightLargeNoPaginator
    ? availH + 0.5 < headH + (rowHeights[0] ?? 0)
    : isLargeTile &&
      availH > 0 &&
      node.rows.length > 1 &&
      naturalH > availH + 0.5 &&
      availH + 0.5 < headH + (rowHeights[0] ?? 0) + CARD_PAGINATOR_HEIGHT;

  const fallbackPageSize = tablePageSize(size);
  const pages: Array<[number, number]> = (() => {
    if ((size === "small" || size === "medium") && availH > 0 && node.rows.length > 0) {
      const bodyAvail = Math.max(0, availH - headH);
      let used = 0;
      let fit = 0;
      for (let i = 0; i < rowHeights.length; i++) {
        const h = rowHeights[i]!;
        if (used + h > bodyAvail + 0.5) break;
        used += h;
        fit += 1;
      }
      return [[0, fit]];
    }
    if (!canPaginate || node.rows.length <= 1) return [[0, node.rows.length]];
    if (tightLargeNoPaginator) {
      const bodyAvail = hideHeader ? availH : Math.max(0, availH - headH);
      let used = 0;
      let fit = 0;
      for (let i = 0; i < rowHeights.length; i++) {
        const h = rowHeights[i]!;
        if (used + h > bodyAvail + 0.5) break;
        used += h;
        fit += 1;
      }
      return [[0, fit]];
    }
    if (isLargeTile && availH > 0) {
      const bodyAvail = hideHeader ? availH : Math.max(0, availH - headH);
      return computeHeightPages(rowHeights, bodyAvail, CARD_PAGINATOR_HEIGHT);
    }
    const out: Array<[number, number]> = [];
    for (let start = 0; start < node.rows.length; start += fallbackPageSize) {
      out.push([start, Math.min(node.rows.length, start + fallbackPageSize)]);
    }
    return out.length > 0 ? out : [[0, 0]];
  })();

  const totalPages = pages.length;
  const pageIdx = Math.min(totalPages - 1, Math.max(0, page));
  const [pageStart, pageEnd] = pages[pageIdx] ?? [0, node.rows.length];
  const reportDroppedRows = useContext(TileDroppedRows);
  const dropKey = useId();
  const droppedRows =
    size === "small" || size === "medium" || tightLargeNoPaginator
      ? Math.max(0, node.rows.length - (pageEnd - pageStart))
      : 0;
  useEffect(() => {
    if (!reportDroppedRows) return;
    reportDroppedRows(dropKey, droppedRows);
    return () => reportDroppedRows(dropKey, 0);
  }, [reportDroppedRows, dropKey, droppedRows]);
  const visibleRows =
    totalPages > 1 || pageEnd < node.rows.length
      ? node.rows.slice(pageStart, pageEnd)
      : node.rows;
  const flexBox =
    (isLargeTile && node.rows.length > 1) ||
    ((size === "small" || size === "medium") && node.rows.length > 0);
  const minH =
    isLargeTile && node.rows.length > 1
      ? Math.min(naturalH, headH + (rowHeights[0] ?? 0))
      : undefined;
  return (
    <div
      ref={wrapRef}
      className={cx(
        "flex w-full min-w-0 flex-col",
        flexBox
          ? cx("grow-0 overflow-hidden", !isLargeTile && "min-h-0")
          : tile && "shrink-0"
      )}
      style={
        flexBox
          ? {
              flexBasis: `${naturalH}px`,
              ...(minH !== undefined ? { minHeight: `${minH}px` } : {}),
              flexShrink: Math.max(1, naturalH / 100),
            }
          : undefined
      }
    >
      <div className="w-full min-w-0 overflow-x-auto">
        <table
          className={cx(
            "w-full border-collapse text-sm tabular-nums",
            tile && !preserveSecondary && "table-fixed"
          )}
        >
          {!hideHeader ? (
            <thead>
              <tr>
                {visibleCols.map((origIdx, visIdx) => (
                  <th
                    key={origIdx}
                    scope="col"
                    className={cx(
                      "border-b-[0.5px] pb-sm text-xs font-medium text-tertiary last:pr-0",
                      smallTwoCol ? "pr-md" : "pr-lg",
                      RULE,
                      smallTwoCol && !preserveSecondary && "w-1/2",
                      preserveSecondary && visIdx === 0 && "w-full max-w-0",
                      preserveSecondary && visIdx === 1 && "w-px whitespace-nowrap",
                      tile
                        ? preserveSecondary && visIdx === 1
                          ? "whitespace-nowrap"
                          : "truncate whitespace-nowrap"
                        : "wrap-normal",
                      alignClass(align[origIdx] ?? "left")
                    )}
                  >
                    {preserveSecondary && visIdx === 1 ? (
                      <span
                        className="block truncate"
                        style={{ maxWidth: `${secondaryMaxW}px` }}
                      >
                        {node.columns[origIdx]}
                      </span>
                    ) : (
                      node.columns[origIdx]
                    )}
                  </th>
                ))}
              </tr>
            </thead>
          ) : null}
          <tbody>
            {visibleRows.map((row, rIdx) => (
              <tr
                key={rIdx}
                className={cx(
                  rIdx < visibleRows.length - 1 && "border-b-[0.5px]",
                  RULE
                )}
              >
                {visibleCols.map((origIdx, visIdx) => {
                  const cell = origIdx < row.length ? row[origIdx]! : null;
                  const obj =
                    cell !== null && typeof cell === "object" ? cell : undefined;
                  const keepIntact = preserveSecondary && visIdx === 1;
                  return (
                    <td
                      key={origIdx}
                      className={cx(
                        "py-sm align-baseline last:pr-0",
                        smallTwoCol ? "pr-md" : "pr-lg",
                        smallTwoCol && !preserveSecondary && "w-1/2",
                        preserveSecondary && visIdx === 0 && "w-full max-w-0",
                        keepIntact && "w-px",
                        tile && "whitespace-nowrap",
                        alignClass(align[origIdx] ?? "left"),
                        visIdx === 0 ? "text-primary" : "text-secondary",
                        obj?.mono && "font-mono text-xs",
                        obj?.tone && obj.tone !== "neutral" && TONE_TEXT[obj.tone]
                      )}
                    >
                      <span
                        className={cx(
                          "items-center gap-sm",
                          // (one line high, a badge in it or not, so its row is as tall as it is counted)
                          tile
                            ? cx(
                                "flex h-5 overflow-hidden",
                                justifyClass(align[origIdx])
                              )
                            : "inline-flex"
                        )}
                        style={
                          keepIntact ? { maxWidth: `${secondaryMaxW}px` } : undefined
                        }
                      >
                        <span className={cx(tile && "min-w-0 truncate")}>
                          {cellText(cell)}
                        </span>
                        {obj?.badge ? (
                          <Badge color={TONE_BADGE[obj.tone ?? "neutral"]} size="sm">
                            {obj.badge}
                          </Badge>
                        ) : null}
                      </span>
                    </td>
                  );
                })}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {canPaginate && onPageChange && totalPages > 1 ? (
        <CardPaginator
          page={pageIdx}
          totalPages={totalPages}
          className={isLargeTile ? "mt-auto" : undefined}
          onPageChange={onPageChange}
        />
      ) : null}
    </div>
  );
}

const cirTabIdOf = (t: CirNode, i: number) =>
  typeof t.props?.id === "string" ? t.props.id : String(i);

function CirTabs(props: CirNodeProps & { node: CirNode }) {
  const messages = useCommaMessages();
  const { cir, node, nodePath, env, localUi, onSetLocalUi } = props;
  const p = node.props ?? {};
  const tabNodes = (node.children ?? [])
    .map((idx, origIdx) => ({ idx, origIdx, tab: cir.nodes[idx] }))
    .filter((entry): entry is { idx: number; origIdx: number; tab: CirNode } =>
      Boolean(entry.tab && entry.tab.type === "Tab" && cirWhen(cir, env, entry.tab))
    );
  const idOf = cirTabIdOf;
  const firstId = tabNodes[0] ? idOf(tabNodes[0].tab, tabNodes[0].origIdx) : "";
  const defaultId =
    typeof p.active === "string" &&
    tabNodes.some((entry) => idOf(entry.tab, entry.origIdx) === p.active)
      ? p.active
      : firstId;
  const localVal = localUi[nodePath];
  const localActive = typeof localVal === "string" ? localVal : defaultId;
  const bind = typeof p.bind === "string" ? p.bind : undefined;
  const boundRaw = bind ? env.state[bind] : undefined;
  const bound = typeof boundRaw === "string" ? boundRaw : undefined;
  const activeId =
    bound && tabNodes.some((entry) => idOf(entry.tab, entry.origIdx) === bound)
      ? bound
      : localActive;
  const activeEntry =
    tabNodes.find((entry) => idOf(entry.tab, entry.origIdx) === activeId) ??
    tabNodes[0];

  const tile = isTileSize(env.size);
  const regular = env.size === "small";
  const tileClip = useContext(TileClip);
  const tileHolds = tile && cirHoldsList(cir, props.nodeIdx, env);
  const fills = cirFills(cir, props.nodeIdx, env);
  // The bar heads its panel as the title heads the body.
  const rowsFirst = cirRowsFirst(cir, activeEntry?.tab.children ?? [], env);
  const tabsOuterRef = useClipOverflow<HTMLDivElement>(
    tile && tileClip !== null,
    tileClip?.bodyRef ?? null
  );
  const panelRef = useClipOverflow<HTMLDivElement>(
    tile && tileClip !== null,
    tileClip?.bodyRef ?? null
  );
  const activePanelPath = activeEntry
    ? `${nodePath}.t${activeEntry.origIdx}`
    : nodePath;
  const panelEntries =
    activeEntry && tile && !activeEntry.tab.each
      ? cirVisibleEntries(cir, activeEntry.tab.children ?? [], activePanelPath, env)
      : null;
  return (
    <div
      ref={tabsOuterRef}
      className={cx(
        "flex min-w-0 flex-col",
        tile ? cx("min-h-0 flex-1 gap-sm", CUT) : "gap-lg",
        fills && "grow"
      )}
    >
      <ButtonGroup
        variant="segmented"
        size="medium"
        singleLine
        compact={tile}
        aria-label={(typeof p.id === "string" && p.id) || messages.ui_tabs()}
        className={cx(
          tabNodes.length >= 4 ? "w-full" : "self-start",
          tile && !rowsFirst && "mb-xs"
        )}
        items={tabNodes.map(({ tab, origIdx }) => {
          const label = cirStr(cir, env, tab.props?.label);
          const badge =
            tab.props?.badge !== undefined ? cirStr(cir, env, tab.props.badge) : "";
          return { id: idOf(tab, origIdx), label: badge ? `${label} ${badge}` : label };
        })}
        value={activeEntry ? idOf(activeEntry.tab, activeEntry.origIdx) : firstId}
        onChange={(id) => {
          onSetLocalUi(nodePath, id);
          applyBindAndChange(bind ?? "", id, node.onChange, props);
        }}
      />
      {activeEntry ? (
        <div
          ref={panelRef}
          role="tabpanel"
          data-clip-skip="1"
          className={cx(
            "flex min-w-0 flex-col gap-lg",
            tile && cx("min-h-0 flex-1 overflow-clip", CUT),
            fills && "grow",
            tileHolds && "min-h-0 flex-1"
          )}
        >
          {panelEntries ? (
            renderTileGroupedEntries(
              { ...props, nodePath: activePanelPath },
              panelEntries,
              regular,
              (idx) => cirHoldsList(cir, idx, env) || cirIsTabsNode(cir, idx, env)
            )
          ) : (
            <CirChildren
              key={idOf(activeEntry.tab, activeEntry.origIdx)}
              {...props}
              nodePath={activePanelPath}
              node={activeEntry.tab}
            />
          )}
        </div>
      ) : null}
    </div>
  );
}

function CirCollapse(props: CirNodeProps & { node: CirNode }) {
  const { cir, node, nodePath, env, localUi, onSetLocalUi } = props;
  const p = node.props ?? {};
  const bind = typeof p.bind === "string" ? p.bind : undefined;
  const open = isCirCollapseOpen(node, nodePath, env, localUi);

  return (
    <Collapse open={open} className="flex min-w-0 flex-col">
      <button
        type="button"
        aria-expanded={open}
        onClick={() => {
          const next = !open;
          onSetLocalUi(nodePath, next);
          applyBindAndChange(bind ?? "", next, node.onChange, props);
        }}
        className="flex w-full cursor-pointer items-center justify-between gap-md border-0 bg-transparent p-0 py-xs text-left"
      >
        <span className="flex min-w-0 flex-col gap-xxs">
          <span className="text-sm font-medium text-primary">
            {cirStr(cir, env, p.title)}
          </span>
          {p.subtitle !== undefined ? (
            <span className="text-xs text-tertiary">
              {cirStr(cir, env, p.subtitle)}
            </span>
          ) : null}
        </span>
        <ChevronDownSmallIcon
          aria-hidden
          className={cx(
            "size-4 shrink-0 text-fg-quaternary transition-transform",
            open && "rotate-180"
          )}
        />
      </button>
      <CollapseContent className="flex min-w-0 flex-col gap-lg pt-md">
        <CirChildren {...props} node={node} />
      </CollapseContent>
    </Collapse>
  );
}

/**
 * A figure's type at each size, on a line close to it: digits hang nothing under
 * their baseline, and a title's leading would part them from their label.
 */
const FIGURE_TYPE: Record<ReturnType<typeof figureSize>, string> = {
  36: "text-title-1 leading-10",
  30: "text-display-sm leading-8.5",
  24: "text-title-2 leading-7",
  20: "text-title-3 leading-6",
  18: "text-lg leading-5.5",
  15: "text-md leading-5",
  13: "text-sm leading-4.5",
  12: "text-xs leading-4",
};

type FigureSize = ReturnType<typeof figureSize>;

type Metric = Extract<ViewNode, { type: "metric" }>;

const metricWords = ({ value, unit }: Metric, text: TextOf) =>
  figureWords(typeof value === "number" ? value : text(value), unit ? text(unit) : "");

type TextOf = (template: string) => string;

/**
 * A metric with no box of its own: the label quiet, the figure the widget's
 * hero (`text-title-2` three or more to a row), its unit on its baseline, a
 * change as a low-chroma pill.
 */
function DeclarativeMetric({
  node,
  text,
  size,
  slotKey,
}: {
  node: Extract<ViewNode, { type: "metric" }>;
  text: TextOf;
  size: ViewSize;
  slotKey?: string | undefined;
}) {
  const tile = isTileSize(size);
  const { value, unit } = metricWords(node, text);
  const roll = useContext(MetricRoll);
  const valSlotKey = slotKey ? `${slotKey}:v` : undefined;
  const deltaSlotKey = slotKey ? `${slotKey}:d` : undefined;
  const delta = node.delta;
  const deltaText = delta
    ? `${delta.direction === "down" ? "↓ " : delta.direction === "up" ? "↑ " : ""}${text(delta.value)}`
    : "";
  const deltaInk =
    !delta || delta.direction === "flat"
      ? "text-tertiary"
      : (delta.good ?? delta.direction !== "down")
        ? "text-success-primary"
        : "text-error-primary";

  const valRoll = useRollingNumber({
    value,
    trigger: roll?.trigger,
    isRefresh: roll?.isRefresh,
    slotKey: valSlotKey,
    slotHistory: roll?.slots,
  });
  const deltaRoll = useRollingNumber({
    value: deltaText,
    trigger: roll?.trigger,
    isRefresh: roll?.isRefresh,
    slotKey: deltaSlotKey,
    slotHistory: roll?.slots,
  });

  const shownDeltaInkRef = useRef(deltaInk);
  const shownDeltaSlotRef = useRef(deltaSlotKey);
  if (deltaSlotKey !== shownDeltaSlotRef.current || !deltaRoll.isPending) {
    shownDeltaSlotRef.current = deltaSlotKey;
    shownDeltaInkRef.current = deltaInk;
  }
  const activeDeltaInk = deltaRoll.isPending ? shownDeltaInkRef.current : deltaInk;

  const room = useContext(Room);
  const fontRev = useContext(LeadFontRev);
  const measureWidth = useMemo(
    () => (t: string, fs: number, tab: boolean) =>
      measureMetricDomWidth(t, fs, tab, fontRev, tile),
    [fontRev, tile]
  );
  const minSize = figureMinSizeFor(size);
  const aroundCap = useContext(FigureCap);
  const cap = aroundCap || (tile ? 36 : 30);
  // Where not even the least type has room for both, the figure stays whole and its unit is only read out.
  const unitFits =
    !tile ||
    !unit ||
    figureWidth(valRoll.displayText, unit, minSize, measureWidth) <= room;
  const uEff = unitFits ? unit : "";
  const rawFigure = fitFigurePx(
    valRoll.displayText,
    uEff,
    room,
    cap,
    minSize,
    measureWidth,
    !uEff
  );
  // Bidirectional rolling lock for standalone metrics (Grid-level lock is handled in CirGrid via FigureCap).
  const prevValueRef = useRef(value);
  const lockedRef = useRef<{ value: string; px: number } | null>(null);
  if (!aroundCap && (valRoll.isPending || valRoll.phase.kind === "rolling")) {
    const fromFit = fitFigurePx(
      prevValueRef.current,
      uEff,
      room,
      cap,
      minSize,
      measureWidth,
      !uEff
    );
    const toFit = fitFigurePx(value, uEff, room, cap, minSize, measureWidth, !uEff);
    lockedRef.current = {
      value,
      px: Math.min(fromFit, toFit),
    };
  } else {
    if (lockedRef.current && lockedRef.current.value !== value) {
      lockedRef.current = null;
    }
    prevValueRef.current = value;
  }
  const figure = aroundCap
    ? rawFigure
    : lockedRef.current
      ? lockedRef.current.px
      : rawFigure;
  const figureTypeClass = FIGURE_TYPE[figure as FigureSize];
  const level = useContext(Level);
  return (
    <div
      className={cx(
        "flex min-w-0 shrink-0 flex-col gap-xxs",
        // Figures side by side stand on one line where a label takes two.
        level && "justify-between"
      )}
    >
      {node.label ? (
        <span
          className={cx(
            "text-tertiary",
            tile
              ? cx("truncate text-xs", size === "small" && "leading-[14px]")
              : "line-clamp-2 text-sm"
          )}
        >
          {text(node.label)}
        </span>
      ) : null}
      <div className="flex min-w-0 items-baseline gap-xs">
        <span
          title={!unitFits && unit ? `${valRoll.displayText} ${unit}` : undefined}
          aria-label={unit ? `${valRoll.displayText} ${unit}` : valRoll.displayText}
          style={
            figureTypeClass
              ? undefined
              : { fontSize: `${figure}px`, lineHeight: `${Math.ceil(figure * 1.25)}px` }
          }
          className={cx(
            "tracking-tight text-primary tabular-nums",
            tile ? "overflow-x-clip font-medium whitespace-nowrap" : "font-semibold",
            figureTypeClass
          )}
        >
          <RollingNumberView key={valSlotKey} handle={valRoll} />
        </span>
        {unit ? (
          <span
            ref={valRoll.trailRef}
            className={cx(
              !unitFits && "sr-only",
              "font-medium whitespace-nowrap text-tertiary",
              figure <= 24 ? "text-sm" : "text-md"
            )}
          >
            {unit}
          </span>
        ) : null}
      </div>
      {delta || node.caption ? (
        <span
          className={cx(
            "flex items-center gap-x-sm gap-y-xxs text-xs text-tertiary",
            size !== "small" && "pt-xxs",
            tile ? "whitespace-nowrap" : "flex-wrap"
          )}
        >
          {delta ? (
            <span
              className={cx(
                "shrink-0 rounded-full bg-[color-mix(in_srgb,currentColor_10%,transparent)] px-sm font-medium tabular-nums",
                activeDeltaInk
              )}
            >
              <RollingNumberView key={deltaSlotKey} handle={deltaRoll} />
            </span>
          ) : null}
          {node.caption ? (
            <span className={cx(tile && "truncate")}>{text(node.caption)}</span>
          ) : null}
        </span>
      ) : null}
    </div>
  );
}

/** A label on a plot: centred on its point, flush with the plot's ends near them. */
const edgeClass = (pct: number) =>
  pct <= 8 ? "" : pct >= 92 ? "-translate-x-full" : "-translate-x-1/2";

/**
 * A draft against its revision in a reading well, at `leading-6` so wrapped
 * highlights never touch: added words on a low-chroma green wash, removed ones
 * a muted red struck through on a red one; a quiet legend under it.
 */
function DeclarativeDiff({
  node,
  text,
}: {
  node: Extract<ViewNode, { type: "diff" }>;
  text: TextOf;
}) {
  const messages = useCommaMessages();
  return (
    <div className="flex min-w-0 flex-col gap-sm">
      {node.title ? (
        <span className="text-sm font-medium text-primary">{text(node.title)}</span>
      ) : null}
      <p className="m-0 text-sm leading-6 break-words whitespace-pre-wrap text-secondary">
        {node.segments.map((seg, idx) =>
          seg.kind === "add" ? (
            <ins
              key={idx}
              className="rounded-xs bg-[color-mix(in_srgb,var(--color-fg-success-primary)_13%,transparent)] text-primary no-underline [box-decoration-break:clone] dark:bg-[color-mix(in_srgb,var(--color-fg-success-primary)_20%,transparent)]"
            >
              {seg.text}
            </ins>
          ) : seg.kind === "del" ? (
            <del
              key={idx}
              className="rounded-xs bg-[color-mix(in_srgb,var(--color-fg-error-primary)_8%,transparent)] text-[color-mix(in_srgb,var(--color-text-error-primary)_72%,var(--color-text-tertiary))] [box-decoration-break:clone] dark:bg-[color-mix(in_srgb,var(--color-fg-error-primary)_14%,transparent)]"
            >
              {seg.text}
            </del>
          ) : (
            <span key={idx}>{seg.text}</span>
          )
        )}
      </p>
      <div className="flex gap-lg pt-xxs text-xs text-tertiary">
        <span className="inline-flex items-center gap-xs">
          <span aria-hidden className="size-1.5 rounded-full bg-fg-error-primary" />
          {messages.chat_ui_diff_removed()}
        </span>
        <span className="inline-flex items-center gap-xs">
          <span aria-hidden className="size-1.5 rounded-full bg-fg-success-primary" />
          {messages.chat_ui_diff_added()}
        </span>
      </div>
    </div>
  );
}

/**
 * A timeline in a well: one lane per range on a shared scale, each span a
 * capsule in a calm neutral on a faint track; faint rules at the ticks through
 * every lane; a range in the accent also lays a translucent band down through
 * all the lanes, so where they meet reads at a glance.
 */
function DeclarativeRangeBar({
  node,
  text,
}: {
  node: Extract<ViewNode, { type: "range_bar" }>;
  text: TextOf;
}) {
  const span = node.max - node.min || 1;
  const at = (v: number) =>
    ((Math.max(node.min, Math.min(node.max, v)) - node.min) / span) * 100;
  const labelled = node.ranges.some((r) => r.label);
  const ticks = node.ticks ?? [];
  const tickAt = (k: number) =>
    ticks.length === 1 ? 0 : (k / (ticks.length - 1)) * 100;
  return (
    <div className="flex min-w-0 flex-col gap-md">
      {node.label ? (
        <span className="text-sm font-medium text-primary">{text(node.label)}</span>
      ) : null}
      <div className="flex min-w-0 gap-md">
        {labelled ? (
          <div className="flex w-24 shrink-0 flex-col gap-md">
            {node.ranges.map((range, idx) => (
              <span
                key={idx}
                className={cx(
                  "truncate text-xs",
                  range.tone === "brand" ? "font-medium text-primary" : "text-secondary"
                )}
              >
                {range.label ? text(range.label) : ""}
              </span>
            ))}
          </div>
        ) : null}
        <div className="relative flex min-w-0 flex-1 flex-col gap-sm">
          <div className="relative flex flex-col gap-md">
            {ticks.map((_, k) => (
              <span
                key={`rule-${k}`}
                aria-hidden
                className="absolute inset-y-0 w-[0.5px] -translate-x-1/2"
                style={{ left: `${tickAt(k)}%`, background: ink(10) }}
              />
            ))}
            {node.ranges.map((range, idx) =>
              range.tone === "brand" && range.end > range.start ? (
                <span
                  key={`band-${idx}`}
                  aria-hidden
                  className="absolute -inset-y-xs rounded-xs bg-[color-mix(in_srgb,var(--dv-accent)_10%,transparent)] dark:bg-[color-mix(in_srgb,var(--dv-accent)_16%,transparent)]"
                  style={{
                    left: `${at(range.start)}%`,
                    width: `${at(range.end) - at(range.start)}%`,
                  }}
                />
              ) : null
            )}
            {node.ranges.map((range, idx) => (
              <div key={idx} className="relative flex h-[1.125rem] items-center">
                <div
                  className="relative h-3 w-full rounded-full"
                  style={{ background: ink(5) }}
                >
                  <div
                    className={cx(
                      "absolute inset-y-0 min-w-3 rounded-full",
                      TONE_FILL[range.tone ?? "neutral"]
                    )}
                    style={{
                      left: `${at(range.start)}%`,
                      width: `${at(range.end) - at(range.start)}%`,
                    }}
                  />
                </div>
              </div>
            ))}
          </div>
          {ticks.length > 0 ? (
            <div className="relative h-4 text-micro text-quaternary tabular-nums">
              {ticks.map((tick, k) => (
                <span
                  key={k}
                  className={cx(
                    "absolute top-0",
                    k === 0
                      ? ""
                      : k === ticks.length - 1
                        ? "-translate-x-full"
                        : "-translate-x-1/2"
                  )}
                  style={{ left: `${tickAt(k)}%` }}
                >
                  {tick}
                </span>
              ))}
            </div>
          ) : null}
        </div>
      </div>
    </div>
  );
}

/** Whether a bar-chart x-axis label has natural break opportunities (spaces, hyphens, slashes, or CJK). */
const canWrapChartLabel = (label: string) =>
  /[\s/\-·\u2E80-\u9FFF\uF900-\uFAFF\u3040-\u30FF\uAC00-\uD7AF]/.test(label);

/** Approximate display column width (CJK / wide characters count as 2, ASCII as 1). */
const chartLabelDisplayWidth = (label: string) => {
  let width = 0;
  for (const ch of label) {
    width += (ch.codePointAt(0) ?? 0) >= 0x1100 ? 2 : 1;
  }
  return width;
};

/**
 * A chart in a well: its title and unit, then the plot. A line is a smooth
 * curve over a soft wash with its points, the last one ringed and its figure
 * over it; bars are slim, rounded on top, quiet but for the peak in the
 * accent. Faint dashed grid lines at round values, the range from
 * `chartDomain`. Pion: `duv_chart_node`.
 */
function DeclarativeChart({ node }: { node: Extract<ViewNode, { type: "chart" }> }) {
  const messages = useCommaMessages();
  const lineLabel = node.title || messages.ui_line_chart();
  const plotHeight = "h-36";
  const sign = isCurrencySign(node.unit) ? node.unit.trim() : "";
  const tail = tightUnit(node.unit);
  const unit = sign || tail ? "" : node.unit;
  const figureOf = (v: number) =>
    `${v < 0 ? "-" : ""}${sign}${formatFigure(Math.abs(v))}${tail}`;
  const narrow = useContext(Room) < 240;
  const hue = useHue(node.tone);
  const inks = hue.toned ? hueInks(hue.fill) : SERIES_INK;
  const point = hue.toned ? hue.fill : "var(--dv-accent)";
  const series = useMemo(() => {
    if (node.series && node.series.length > 0) return node.series;
    if (node.values && node.values.length > 0)
      return [{ name: node.title ?? "", values: node.values }];
    return [];
  }, [node.series, node.values, node.title]);
  const gradientId = `dv-wash-${useId().replace(/:/g, "")}`;
  const n = node.labels.length;
  if (n === 0 || series.length === 0) return null;
  const all = series.flatMap((s) => s.values.slice(0, n));
  const [base, top] = chartDomain(all);
  const ticks = chartTicks(base, top);
  const single = series.length === 1;
  const first = series[0]!.values;
  let peak = -1;
  first.slice(0, n).forEach((v, i) => {
    if (peak < 0 || v > first[peak]!) peak = i;
  });
  const last = Math.min(first.length, n) - 1;
  const isLine = node.chart === "line";
  // Heights in percent of the plot's value band (under its head room).
  const y = (v: number) => (1 - (Math.max(base, v) - base) / (top - base)) * 100;
  const x = (i: number) =>
    isLine ? (n === 1 ? 50 : (i / (n - 1)) * 100) : ((i + 0.5) / n) * 100;
  const tickLabels = ticks.map(figureOf);
  const groups = series.length;
  const mark = isLine ? last : single ? peak : -1;
  // A line that falls into its last point would run through a figure over it:
  // the figure stands under the point where there is room and no other line.
  const markUnder =
    isLine &&
    last > 0 &&
    first[last - 1]! > first[last]! &&
    y(first[last]!) <= 75 &&
    series.slice(1).every((s) => (s.values[last] ?? first[last]!) >= first[last]!);
  const barGrid = !isLine && n <= 8;
  const maxDisplayWidth = Math.max(0, ...node.labels.map(chartLabelDisplayWidth));
  const maxSlots = maxDisplayWidth > 12 || narrow ? 3 : maxDisplayWidth > 7 ? 4 : 5;
  const stride = Math.max(1, Math.ceil(n / maxSlots));
  const stepPct = isLine
    ? n === 1
      ? 100
      : (stride / (n - 1)) * 100
    : (stride / n) * 100;
  const labelShown = (i: number) =>
    isLine ? (n - 1 - i) % stride === 0 : i % stride === 0;

  return (
    <figure className="m-0 flex min-w-0 shrink-0 flex-col gap-lg">
      {node.title || unit ? (
        <figcaption className="flex items-baseline gap-sm text-sm">
          {node.title ? (
            <span className="font-medium text-primary">{node.title}</span>
          ) : null}
          {unit ? <span className="text-xs text-tertiary">{unit}</span> : null}
        </figcaption>
      ) : null}
      <div className="flex min-w-0 text-micro tabular-nums">
        {/* The values' gutter, sized to the widest rendered tick in the active font. */}
        <div
          className={cx(
            "relative max-w-[35%] shrink-0 text-right text-quaternary",
            plotHeight
          )}
        >
          {(tickLabels.length > 0 ? tickLabels : ["0"]).map((text, idx) => (
            <span
              key={idx}
              aria-hidden
              className="invisible block h-0 overflow-hidden pr-sm whitespace-nowrap"
            >
              {text}
            </span>
          ))}
          <div className="absolute inset-x-0 top-[calc(var(--text-xs--line-height)+var(--spacing-xs))] bottom-0">
            {ticks.map((t) => (
              <span
                key={t}
                className="absolute right-sm -translate-y-1/2 whitespace-nowrap"
                style={{ top: `${y(t)}%` }}
              >
                {figureOf(t)}
              </span>
            ))}
          </div>
        </div>
        <div className="relative min-w-0 flex-1">
          <div className={cx("relative", plotHeight, isLine && "mr-md")}>
            <div className="absolute inset-x-0 top-[calc(var(--text-xs--line-height)+var(--spacing-xs))] bottom-0">
              {ticks
                .filter((t) => t > base)
                .map((t) => (
                  <span
                    key={t}
                    aria-hidden
                    className="absolute inset-x-0 border-t-[0.75px] border-dashed"
                    style={{ top: `${y(t)}%`, borderColor: ink(12) }}
                  />
                ))}
              {isLine ? (
                <svg
                  viewBox="0 0 100 100"
                  preserveAspectRatio="none"
                  className="absolute inset-0 size-full overflow-visible"
                  aria-label={lineLabel}
                >
                  <title>{lineLabel}</title>
                  <defs>
                    <linearGradient id={gradientId} x1="0" y1="0" x2="0" y2="1">
                      <stop offset="0" stopColor={inks[0]} stopOpacity="0.09" />
                      <stop offset="1" stopColor={inks[0]} stopOpacity="0" />
                    </linearGradient>
                  </defs>
                  {series.toReversed().map((s, rIdx) => {
                    const sIdx = series.length - 1 - rIdx;
                    const pts = s.values
                      .slice(0, n)
                      .map((v, i) => [x(i), y(v)] as const);
                    const d = monotonePath(pts);
                    return (
                      <g key={sIdx}>
                        {sIdx === 0 && pts.length > 1 ? (
                          <path
                            d={`${d} L${pts[pts.length - 1]![0]} 100 L${pts[0]![0]} 100 Z`}
                            fill={`url(#${gradientId})`}
                          />
                        ) : null}
                        <path
                          d={d}
                          fill="none"
                          stroke={inks[sIdx % inks.length]}
                          strokeWidth={sIdx === 0 ? 2.5 : 1.5}
                          vectorEffect="non-scaling-stroke"
                          strokeLinecap="round"
                          strokeLinejoin="round"
                        />
                      </g>
                    );
                  })}
                </svg>
              ) : null}
              {isLine
                ? first.slice(0, n).map((v, i) =>
                    // Only the latest point is marked: a vermilion dot ringed in
                    // the face, a soft halo round it.
                    i === last ? (
                      <span
                        key={i}
                        aria-hidden
                        className="absolute size-[1.125rem] -translate-1/2 rounded-full"
                        style={{
                          left: `${x(i)}%`,
                          top: `${y(v)}%`,
                          background: thin(point, 18),
                        }}
                      >
                        <span
                          className="absolute inset-[0.3125rem] rounded-full ring-2 ring-[var(--color-bg-popup-secondary)]"
                          style={{ background: point }}
                        />
                      </span>
                    ) : null
                  )
                : node.labels.map((label, i) => (
                    <div
                      key={i}
                      className="absolute inset-y-0 flex items-end justify-center gap-xxs"
                      style={{ left: `${(i / n) * 100}%`, width: `${100 / n}%` }}
                    >
                      {series.map((s, sIdx) => {
                        const v = s.values[i] ?? base;
                        return (
                          // A full pill; the peak
                          // solid in the ink, the rest drawn as outlines.
                          <div
                            key={sIdx}
                            title={`${s.name ? `${s.name}, ` : ""}${label}: ${figureOf(v)}`}
                            className={cx(
                              "rounded-full",
                              single && i !== peak
                                ? "border-[1.25px] border-[color-mix(in_srgb,var(--color-text-primary)_22%,transparent)] dark:border-[color-mix(in_srgb,var(--color-text-primary)_30%,transparent)]"
                                : undefined
                            )}
                            style={{
                              height: `max(${100 - y(v)}%, var(--spacing-sm))`,
                              width: `clamp(var(--spacing-sm), ${(56 / groups).toFixed(2)}%, calc(var(--spacing-3xl) + var(--spacing-xs)))`,
                              background: single
                                ? i === peak
                                  ? inks[0]
                                  : undefined
                                : inks[sIdx % inks.length],
                            }}
                          />
                        );
                      })}
                    </div>
                  ))}
              {mark >= 0 && mark < first.length ? (
                <span
                  className={cx(
                    "absolute whitespace-nowrap text-xs font-semibold text-primary",
                    markUnder ? "pt-sm" : "-translate-y-full pb-sm",
                    edgeClass(x(mark))
                  )}
                  style={{ left: `${x(mark)}%`, top: `${y(first[mark]!)}%` }}
                >
                  {figureOf(first[mark]!)}
                </span>
              ) : null}
            </div>
            <span
              aria-hidden
              className="absolute inset-x-0 bottom-0 border-t"
              style={{ borderColor: ink(16) }}
            />
          </div>
          {barGrid ? (
            <div
              className="mt-sm grid items-start gap-x-xxs text-center"
              style={{ gridTemplateColumns: `repeat(${n}, minmax(0, 1fr))` }}
            >
              {node.labels.map((label, i) => (
                <span
                  key={i}
                  title={label}
                  className={cx(
                    "min-w-0",
                    canWrapChartLabel(label) ? "line-clamp-2" : "truncate",
                    single && i === peak ? "font-medium text-primary" : "text-tertiary"
                  )}
                >
                  {label}
                </span>
              ))}
            </div>
          ) : (
            <div className={cx("relative mt-sm h-4", isLine && "mr-md")}>
              {node.labels.map((label, i) => {
                if (!labelShown(i)) return null;
                const pct = x(i);
                const isLeftEdge = pct <= 8;
                const isRightEdge = pct >= 92;
                const isEdge = isLeftEdge || isRightEdge;
                const anchorPct =
                  !isLine && isLeftEdge ? 0 : !isLine && isRightEdge ? 100 : pct;
                const maxW =
                  n === 1 ? "100%" : `calc(${(isEdge ? 0.64 : 0.72) * stepPct}% - 4px)`;
                return (
                  <span
                    key={i}
                    title={label}
                    className={cx(
                      "absolute top-0 truncate whitespace-nowrap",
                      edgeClass(anchorPct),
                      (isLine ? i === last : single && i === peak)
                        ? "font-medium text-primary"
                        : "text-tertiary"
                    )}
                    style={{ left: `${anchorPct}%`, maxWidth: maxW }}
                  >
                    {label}
                  </span>
                );
              })}
            </div>
          )}
        </div>
      </div>
      {series.length > 1 ? (
        <div className="flex flex-wrap gap-x-lg gap-y-xs text-xs text-tertiary">
          {series.map((s, sIdx) => (
            <span key={sIdx} className="inline-flex items-center gap-xs">
              <span
                className="inline-block size-1.5 rounded-full"
                style={{ background: inks[sIdx % inks.length] }}
              />
              {s.name}
            </span>
          ))}
        </div>
      ) : null}
    </figure>
  );
}

/** A figure's type in a gauge: smaller the longer it is. */
const gaugeType = (value: string, d: number) => {
  const long = Array.from(value).length;
  if (d <= 80) return "text-sm";
  return FIGURE_TYPE[long > 7 ? 15 : long > 4 ? 20 : 24];
};

/**
 * A value on a curved scale: a ring open at its foot, or a half round, filled
 * from its start with a light point at the value; the figure in it, a quiet
 * line under that and the scale's ends at its tips. Pion: `duv_gauge_node`.
 */
function DeclarativeGauge({
  node,
  state,
  size,
  text,
}: {
  node: Extract<ViewNode, { type: "gauge" }>;
  state: ViewState;
  size: ViewSize;
  text: TextOf;
}) {
  // In a sub-card or a grid of three it is a small one.
  const room = useContext(Room);
  const mediumSide = useContext(MediumSideVisual);
  const dense = useContext(FigureCap) !== 0 && room < 120;
  const hue = useHue(node.tone);
  const arc = node.style === "arc";
  const tile = isTileSize(size);
  const ends = node.ends?.length ? node.ends.map(text) : undefined;
  // A tile's ring with its ends, 88 and their line, is as tall as one without: what one cell has under its head.
  const ring = mediumSide ? 76 : tile ? (ends ? 88 : 92) : 128;
  const asked = dense
    ? arc
      ? 80
      : 64
    : arc
      ? mediumSide
        ? 112
        : tile
          ? 120
          : 160
      : ring;
  // (no wider than its column, down to what still holds its figure)
  const d = Math.max(40, Math.min(asked, Math.floor(room)));
  const w = d >= 128 ? 12 : d > 80 ? 10 : 7;
  const min = node.min ?? 0;
  const max = node.max ?? 100;
  const share =
    max > min
      ? Math.max(
          0,
          Math.min(1, (resolveNumericValue(node.value, state) - min) / (max - min))
        )
      : 0;
  const style = arc ? "arc" : "ring";
  const track = gaugePath(style, d, w, 1);
  const filled = gaugePath(style, d, w, share);
  const value = node.valueText ? text(node.valueText) : `${Math.round(share * 100)}%`;
  const label = node.label ? text(node.label) : undefined;
  const tall = gaugeTall(style, d, w, !!ends);
  return (
    <div className="flex min-w-0 shrink-0 flex-col items-center gap-xs">
      <div className="relative" style={{ width: d, height: tall }}>
        <svg
          viewBox={`0 0 ${d} ${tall}`}
          width={d}
          height={tall}
          aria-hidden
          fill="none"
          strokeWidth={w}
          strokeLinecap="round"
          className="block"
        >
          <path d={track.path} stroke={hue.toned ? thin(hue.fill, 18) : ink(8)} />
          {share > 0 ? <path d={filled.path} stroke={hue.fill} /> : null}
          <circle
            cx={filled.end[0]}
            cy={filled.end[1]}
            r={w * 0.28}
            fill={share > 0 ? "var(--color-bg-popup-secondary)" : hue.fill}
          />
        </svg>
        <div
          className={cx(
            "absolute inset-x-0 flex flex-col items-center",
            arc ? "bottom-0" : "top-0 justify-center"
          )}
          style={arc ? undefined : { height: d }}
        >
          <span
            className={cx(
              "font-medium tracking-tight whitespace-nowrap text-primary tabular-nums",
              gaugeType(value, d)
            )}
          >
            {value}
          </span>
          {label && !arc && !dense ? (
            <span
              className="truncate text-center text-micro text-tertiary"
              style={{ maxWidth: d - w * 3.5 }}
            >
              {label}
            </span>
          ) : null}
        </div>
        {ends && !arc ? (
          <div className="absolute inset-x-0 bottom-0 flex justify-between px-[8%] text-micro text-tertiary tabular-nums">
            <span>{ends[0]}</span>
            <span>{ends[1]}</span>
          </div>
        ) : null}
      </div>
      {(arc && (ends || label)) || (dense && label) ? (
        <div
          className="flex items-baseline justify-between gap-xs text-micro text-tertiary tabular-nums"
          style={{ width: d }}
        >
          {ends && arc ? <span>{ends[0]}</span> : null}
          <span className="min-w-0 flex-1 truncate text-center">{label}</span>
          {ends && arc ? <span>{ends[1]}</span> : null}
        </div>
      ) : null}
    </div>
  );
}

/**
 * How far along something is, in one bar: filled, in equal pieces (`steps`), or
 * shared out with a key (`segments`). Pion: `duv_progress_node`.
 */
function DeclarativeProgress({
  node,
  state,
  size,
  text,
}: {
  node: Extract<ViewNode, { type: "progress" }>;
  state: ViewState;
  size: ViewSize;
  text: TextOf;
}) {
  // Under way is not a warning: the accent reads as one along a bar.
  const themed = useContext(Themed);
  const hue = useHue(node.tone === "brand" && !themed ? "neutral" : node.tone);
  const max = typeof node.max === "number" && node.max > 0 ? node.max : 100;
  const val = Math.max(0, Math.min(max, resolveNumericValue(node.value ?? 0, state)));
  const pct = (val / max) * 100;
  const plain = !node.steps && !node.segments;
  const track = hue.toned ? thin(hue.fill, 18) : ink(8);
  const valueText = node.valueText
    ? text(node.valueText)
    : node.segments
      ? undefined
      : `${Math.round(pct)}%`;
  const inks = hueInks(hue.fill);
  const parts = node.segments
    ? segmentShares(node.segments, node.max)
    : { shares: [], rest: 0 };
  const fillOf = (idx: number) => {
    const tone = node.segments?.[idx]?.tone;
    return tone ? SVG_INK[tone]! : inks[idx % inks.length]!;
  };
  const headed = Boolean(node.label || node.valueText || (plain && !isTileSize(size)));
  // A bar with no words over it says itself how far it is.
  const meter = headed
    ? ({ "aria-hidden": true } as const)
    : ({
        role: "progressbar",
        "aria-valuemin": 0,
        "aria-valuemax": max,
        "aria-valuenow": val,
      } as const);
  return (
    <div className="flex min-w-0 shrink-0 flex-col gap-sm">
      {headed ? (
        <div
          className={cx(
            "flex items-baseline justify-between gap-md",
            isTileSize(size) ? "text-xs" : "text-sm"
          )}
        >
          <span
            className={cx(
              "min-w-0 truncate",
              isTileSize(size) ? "text-tertiary" : "text-secondary"
            )}
          >
            {node.label ? text(node.label) : undefined}
          </span>
          <span className="shrink-0 font-medium text-primary tabular-nums">
            {valueText}
          </span>
        </div>
      ) : null}
      {node.segments ? (
        <div
          aria-hidden
          className="flex h-2.5 w-full gap-xxs overflow-hidden rounded-full"
        >
          {parts.shares.map((share, idx) =>
            share > 0 ? (
              <span
                key={idx}
                className="min-w-1 rounded-xxs"
                style={{ flex: `${share} 1 0`, background: fillOf(idx) }}
              />
            ) : null
          )}
          {parts.rest > 0 ? (
            <span
              className="rounded-xxs"
              style={{ flex: `${parts.rest} 1 0`, background: track }}
            />
          ) : null}
        </div>
      ) : node.steps ? (
        <div {...meter} className="flex h-2 w-full gap-xs">
          {Array.from({ length: node.steps }, (_, idx) => (
            <span
              key={idx}
              className="min-w-0 flex-1 overflow-hidden rounded-full"
              style={{ background: track }}
            >
              <span
                className="block h-full rounded-full"
                style={{
                  background: hue.fill,
                  width: `${Math.max(0, Math.min(1, (pct / 100) * node.steps! - idx)) * 100}%`,
                }}
              />
            </span>
          ))}
        </div>
      ) : (
        <div
          {...meter}
          className={cx(
            "w-full overflow-hidden rounded-full",
            isTileSize(size) ? "h-2" : "h-1"
          )}
          style={{
            background: isTileSize(size) ? track : "var(--color-bg-quaternary)",
          }}
        >
          <div
            className="h-full rounded-full"
            style={{ width: `${pct}%`, background: hue.fill }}
          />
        </div>
      )}
      {node.segments ? (
        <div className="flex flex-wrap gap-x-lg gap-y-xxs text-xs">
          {node.segments.map((segment, idx) => (
            <span key={idx} className="inline-flex items-center gap-xs">
              <span
                aria-hidden
                className="size-1.5 rounded-full"
                style={{ background: fillOf(idx) }}
              />
              <span className="text-tertiary">{text(segment.label)}</span>
              <span className="font-medium text-primary tabular-nums">
                {segment.valueText
                  ? text(segment.valueText)
                  : formatFigure(segment.value)}
              </span>
            </span>
          ))}
        </div>
      ) : null}
    </div>
  );
}

/**
 * A chart as a small drawing, its shape alone: a smooth line that gathers
 * toward its marked point, slim pill bars with one in full colour, or a dot per
 * value. Pion: `duv_micro_chart_node`.
 */
function DeclarativeMicroChart({
  node,
  size,
}: {
  node: Extract<ViewNode, { type: "chart" }>;
  size: ViewSize;
}) {
  const messages = useCommaMessages();
  const id = `dv-micro-${useId().replace(/:/g, "")}`;
  const hue = useHue(node.tone);
  const n = node.labels.length;
  const { series, starts, mark, every } = microChart(node, size, useContext(Room));
  if (n === 0 || series[0]!.length === 0) return null;
  const names = node.series ?? [];
  const inks = hue.toned
    ? hueInks(hue.fill)
    : [hue.fill, "var(--dv-accent)", ink(40), ink(20)];
  const quiet = hue.toned ? thin(hue.fill, 30) : ink(16);
  const regular = size === "small";
  const mediumSide = useContext(MediumSideVisual);
  const point = hue.toned ? hue.fill : "var(--dv-accent)";
  const x = (i: number) => (n === 1 ? 50 : (i / (n - 1)) * 100);
  const rows = dotRows(n);
  const cols = Math.ceil(n / rows);
  const labelClass = (i: number) =>
    i === mark ? "font-medium text-primary" : "text-tertiary";

  const untitledSmall =
    regular && !node.title && names.length <= 1 && node.chart !== "dots";
  const plot =
    node.chart === "dots" ? (
      <div
        className="grid gap-xs"
        style={{ gridTemplateColumns: `repeat(${cols}, minmax(0, 1fr))` }}
      >
        {series[0]!.map((v, i) => (
          <span key={i} className="flex justify-center">
            <span
              title={`${node.labels[i]}: ${formatFigure(node.values?.[i] ?? 0)}`}
              className={cx(
                "aspect-square w-full rounded-full",
                regular ? "max-w-3" : rows === 1 ? "max-w-5" : "max-w-3.5",
                i === mark && "outline-[1.5px] outline-offset-2"
              )}
              style={{
                background:
                  v > 0
                    ? thin(hue.fill, 35 + 65 * v)
                    : hue.toned
                      ? thin(hue.fill, 16)
                      : ink(8),
                outlineColor: point,
              }}
            />
          </span>
        ))}
      </div>
    ) : (
      <div
        className={cx(
          "relative",
          regular
            ? untitledSmall
              ? "min-h-2.5 flex-1"
              : "min-h-4 flex-1"
            : mediumSide
              ? "min-h-6 flex-1"
              : isTileSize(size)
                ? "min-h-13 grow"
                : "h-20"
        )}
      >
        {node.chart === "line" ? (
          <div
            className={cx(
              "absolute",
              regular ? "inset-y-1" : "inset-y-2.25",
              // (the point's halo keeps inside the plot; an end with no point reaches its edge)
              mark === 0 ? "left-2.25" : "left-0.5",
              mark === n - 1 ? "right-2.25" : "right-0.5"
            )}
          >
            <svg
              viewBox="0 0 100 100"
              preserveAspectRatio="none"
              className="absolute inset-0 size-full overflow-visible"
              // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a drawing made of shapes, read out by its label.
              role="img"
              aria-label={node.title || names[0]?.name || messages.ui_line_chart()}
            >
              <defs>
                <linearGradient
                  id={`${id}-line`}
                  gradientUnits="userSpaceOnUse"
                  x1="0"
                  y1="0"
                  x2="100"
                  y2="0"
                >
                  <stop offset="0" stopColor={inks[0]} stopOpacity="0.3" />
                  <stop offset={x(mark) / 100} stopColor={inks[0]} />
                  {mark < n - 1 ? (
                    <stop
                      offset={x(mark) / 100}
                      stopColor={inks[0]}
                      stopOpacity="0.3"
                    />
                  ) : null}
                </linearGradient>
                <linearGradient id={`${id}-wash`} x1="0" y1="0" x2="0" y2="1">
                  <stop offset="0" stopColor={inks[0]} stopOpacity="0.16" />
                  <stop offset="1" stopColor={inks[0]} stopOpacity="0" />
                </linearGradient>
              </defs>
              {series.toReversed().map((values, rIdx) => {
                const sIdx = series.length - 1 - rIdx;
                const pts = values.map((v, i) => [x(i), (1 - v) * 100] as const);
                const d = monotonePath(pts);
                return (
                  <g key={sIdx}>
                    {sIdx === 0 && pts.length > 1 ? (
                      <path
                        d={`${d} L${pts[pts.length - 1]![0]} 112 L${pts[0]![0]} 112 Z`}
                        fill={`url(#${id}-wash)`}
                      />
                    ) : null}
                    <path
                      d={d}
                      fill="none"
                      stroke={
                        sIdx === 0 ? `url(#${id}-line)` : inks[sIdx % inks.length]
                      }
                      strokeWidth={sIdx === 0 ? 2.25 : 1.5}
                      vectorEffect="non-scaling-stroke"
                      strokeLinecap="round"
                      strokeLinejoin="round"
                    />
                  </g>
                );
              })}
            </svg>
            {mark < n - 1 ? (
              <span
                aria-hidden
                className="absolute -bottom-2.25 border-l border-dashed"
                style={{
                  left: `${x(mark)}%`,
                  top: `${(1 - series[0]![mark]!) * 100}%`,
                  borderColor: ink(20),
                }}
              />
            ) : null}
            <span
              aria-hidden
              className="absolute size-[1.125rem] -translate-1/2 rounded-full"
              style={{
                left: `${x(mark)}%`,
                top: `${(1 - series[0]![mark]!) * 100}%`,
                background: thin(point, 18),
              }}
            >
              <span
                className="absolute inset-[0.25rem] rounded-full ring-2 ring-[var(--color-bg-popup-secondary)]"
                style={{ background: point }}
              />
            </span>
          </div>
        ) : (
          <div
            className="absolute inset-0 grid"
            style={{ gridTemplateColumns: `repeat(${n}, minmax(0, 1fr))` }}
          >
            {node.labels.map((label, i) => (
              <div key={i} className="flex h-full min-w-0 justify-center gap-xxs">
                {series.map((values, sIdx) => {
                  const [a, b] = [starts?.[i] ?? 0, values[i] ?? 0];
                  return (
                    <span
                      key={sIdx}
                      title={`${names[sIdx]?.name ? `${names[sIdx].name}, ` : ""}${label}: ${node.from ? `${formatFigure(node.from[i] ?? 0)}–` : ""}${formatFigure((names[sIdx]?.values ?? node.values)?.[i] ?? 0)}`}
                      className={cx(
                        "relative h-full rounded-full",
                        n <= 4 ? "max-w-6" : "max-w-2.5"
                      )}
                      style={{
                        width: `${64 / series.length}%`,
                        background:
                          node.max === undefined
                            ? undefined
                            : hue.toned
                              ? thin(hue.fill, 14)
                              : ink(6),
                      }}
                    >
                      <span
                        className="absolute inset-x-0 min-h-1 rounded-full"
                        style={{
                          bottom: `${Math.min(a, b) * 100}%`,
                          height: `${Math.abs(b - a) * 100}%`,
                          background:
                            mark >= 0 && i !== mark ? quiet : inks[sIdx % inks.length],
                        }}
                      />
                    </span>
                  );
                })}
              </div>
            ))}
          </div>
        )}
      </div>
    );

  const smallChartMinPx = smallChartMinHeightPx(Boolean(node.title), names.length > 1);
  return (
    <figure
      className={cx(
        "m-0 flex min-w-0 flex-col",
        untitledSmall ? "gap-xxs" : "gap-xs",
        regular && node.chart !== "dots"
          ? "flex-1"
          : mediumSide && node.chart !== "dots"
            ? "min-h-9 flex-1"
            : "shrink-0",
        size === "large" && node.chart !== "dots" && "grow"
      )}
      style={
        regular && node.chart !== "dots"
          ? { minHeight: `${smallChartMinPx}px` }
          : undefined
      }
    >
      {/* (no value is written here, so a unit alone would say nothing) */}
      {node.title ? (
        <figcaption className="flex items-baseline justify-between gap-md">
          <span className="min-w-0 truncate text-xs text-tertiary">{node.title}</span>
          {node.unit ? (
            <span className="text-xs text-tertiary">{node.unit}</span>
          ) : null}
        </figcaption>
      ) : null}
      {plot}
      {every && (node.chart !== "dots" || rows === 1) ? (
        <div
          className={cx(
            "grid text-center text-micro tabular-nums",
            regular && "leading-[12px]",
            node.chart === "dots" && "gap-x-xs pt-xxs"
          )}
          style={{ gridTemplateColumns: `repeat(${n}, minmax(0, 1fr))` }}
        >
          {node.labels.map((label, i) => (
            <span key={i} className={cx("whitespace-nowrap", labelClass(i))}>
              {label}
            </span>
          ))}
        </div>
      ) : (
        <div
          className={cx(
            "flex justify-between gap-md text-micro tabular-nums",
            regular && "leading-[12px]",
            // (the marked dot's ring reaches past its row)
            node.chart === "dots" && "pt-xxs"
          )}
        >
          <span className={cx("truncate", labelClass(0))}>{node.labels[0]}</span>
          {n > 1 ? (
            <span className={cx("truncate", labelClass(n - 1))}>
              {node.labels[n - 1]}
            </span>
          ) : null}
        </div>
      )}
      {names.length > 1 ? (
        <div className="flex flex-wrap gap-x-lg gap-y-xxs text-xs text-tertiary">
          {names.map((s, sIdx) => (
            <span key={sIdx} className="inline-flex items-center gap-xs">
              <span
                className="inline-block size-1.5 rounded-full"
                style={{ background: inks[sIdx % inks.length] }}
              />
              {s.name}
            </span>
          ))}
        </div>
      ) : null}
    </figure>
  );
}
