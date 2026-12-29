import {
  CIR_MAX_LIST_ITEMS,
  CIR_MAX_RENDERED_NODES,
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
  resolveNumericValue,
  rowMarks,
  segmentShares,
  stacksValues,
  stepNumber,
  textLines,
  tightUnit,
  VIEW_ROOM,
  type DeclarativeUiPayload,
  type ViewBrand,
  type ViewGlyph,
  type ViewIcon,
  type ViewListItem,
  type ViewNode,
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
} from "./CirUiPrimitives";
import { useCommaMessages } from "@comma/i18n/react";
import { Avatar } from "@comma/ui/components/avatar";
import { Badge, type BadgeColor } from "@comma/ui/components/Badge";
import { Button, ButtonGroup } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { Collapse, CollapseContent } from "@comma/ui/components/collapse";
import {
  AirplaneIcon,
  BellIcon,
  CalendarIcon,
  CarIcon,
  CheckIcon,
  ChevronDownSmallIcon,
  CircleCheckFilledIcon,
  CircleDashedIcon,
  CircleInfoIcon,
  CircleXFilledIcon,
  ClockIcon,
  CloudIcon,
  CloudySunIcon,
  LoadingCircleIcon,
  MapPinIcon,
  MinusIcon,
  MoonIcon,
  PlusIcon,
  RainIcon,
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
  onRequest: (proposal: string) => void;
  onOpenLink: (url: string) => void;
  /** Opens the tile as a workspace. Without it a view shows no `expand` action. */
  onExpand?: (() => void) | undefined;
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
};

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
      className={cx(Icon && "gap-xs [&_svg]:size-3", className)}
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
 * People by name: each a circle of their initials in a colour that is always
 * theirs, laid over one another. Pion: `duv_faces_node`.
 */
function Faces({ people }: { people: string[] }) {
  const { shown, more } = facePile(people);
  return (
    <span
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- several circles read out as one, by their names.
      role="img"
      aria-label={people.join(", ")}
      className={cx(
        "flex shrink-0 items-center [&>span>span]:size-5 [&>span>span]:text-[9px] [&>span>span]:leading-none",
        people.length > 1 &&
          "-space-x-xxs [&>span]:rounded-full [&>span]:ring-[1.5px] [&>span]:ring-[var(--color-bg-popup-secondary)]"
      )}
    >
      {shown.map((name, idx) => (
        <Avatar key={idx} size="xs" name={name} tint={workspaceTint(name)} />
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
const FigureCap = createContext<0 | FigureSize>(0);

/** Whether figures drawn here stand on one line at the foot of their row. */
const Level = createContext(false);

/** The width the parts drawn here are laid out for. */
const Room = createContext(0);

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

  const env: CirEnv = useMemo(
    () => ({ size, now: nowMs, state }),
    [size, nowMs, state]
  );

  const visibleBudget = useMemo(
    () =>
      cir && validation.ok
        ? computeCirVisibleBudget(cir, env, localUi)
        : EMPTY_VISIBLE_BUDGET,
    [cir, validation.ok, env, localUi]
  );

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
                visibleBudget={visibleBudget}
                localUi={localUi}
                onSetLocalUi={onSetLocalUi}
              />
              {cir.streaming ? <CirStreamingTail /> : null}
            </CirErrorBoundary>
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
      const target = node.cases?.[env.size] ?? node.cases?.default;
      if (target === undefined) return;
      const list = Array.isArray(target) ? target : [target];
      for (let i = 0; i < list.length; i++) {
        walk(list[i]!, env, `${path}.m${i}`);
      }
      return;
    }

    if (node.type === "Tabs") {
      const tabNodes = (node.children ?? [])
        .map((idx) => ({ idx, tab: cir.nodes[idx] }))
        .filter((e): e is { idx: number; tab: CirNode } => Boolean(e.tab));
      const firstId = tabNodes[0] ? cirTabIdOf(tabNodes[0].tab, 0) : "";
      const defaultId =
        typeof p.active === "string" &&
        tabNodes.some((e, i) => cirTabIdOf(e.tab, i) === p.active)
          ? p.active
          : firstId;
      const bind = typeof p.bind === "string" ? p.bind : undefined;
      const boundRaw = bind ? env.state[bind] : undefined;
      const bound = typeof boundRaw === "string" ? boundRaw : undefined;
      const localVal = localUi[path];
      const localActive = typeof localVal === "string" ? localVal : defaultId;
      const activeId =
        bound && tabNodes.some((e, i) => cirTabIdOf(e.tab, i) === bound)
          ? bound
          : localActive;
      const activeEntry =
        tabNodes.find((e, i) => cirTabIdOf(e.tab, i) === activeId) ?? tabNodes[0];
      if (activeEntry) {
        const activeIdx = tabNodes.indexOf(activeEntry);
        walkChildren(activeEntry.tab, env, `${path}.t${activeIdx}`);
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

    if (node.type === "Surface" && !node.each && isTileSize(env.size)) {
      const kids = node.children ?? [];
      const rawShown = kids.filter((idx) => {
        const c = cir.nodes[idx];
        return c && cirWhen(cir, env, c);
      });
      if (rawShown.length === 1) {
        const only = cir.nodes[rawShown[0]!];
        if (
          only?.type === "Stack" &&
          !only.each &&
          only.when === undefined &&
          (!only.props?.align || only.props.align === "stretch")
        ) {
          const stackKids = only.children ?? [];
          for (let i = 0; i < stackKids.length; i++) {
            walk(stackKids[i]!, env, `${path}.s${i}`);
          }
          return;
        }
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
  onRequest: (proposal: string) => void;
  onOpenLink: (url: string) => void;
  onExpand?: (() => void) | undefined;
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
  onExpand: (() => void) | undefined
): boolean {
  if (handlerIdx === undefined) return false;
  const ops = cir.handlers[handlerIdx];
  if (!ops || ops.length === 0) return false;
  const onlyExpand = ops.every((op) => op[0] === "expand");
  if (onlyExpand && (!isTileSize(size) || !onExpand)) return false;
  return true;
}

function invokeCirHandler(
  handlerIdx: number | undefined,
  props: CirNodeProps,
  eventValue?: CirValue
): Promise<boolean> | boolean {
  if (handlerIdx === undefined) return false;
  const { cir, env, onUpdateState, onRequest, onOpenLink, onExpand } = props;
  let copiedText: string | undefined;
  let reqText: string | undefined;
  let openUrlStr: string | undefined;
  let shouldExpand = false;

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
    return outcome.stateChanged ? outcome.nextState : prev;
  });

  if (reqText) onRequest(reqText);
  if (openUrlStr) onOpenLink(openUrlStr);
  if (shouldExpand && isTileSize(env.size)) onExpand?.();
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
  const { cir, env, onUpdateState, onRequest, onOpenLink, onExpand } = props;
  const validKey = bindKey && isValidCirStateKey(bindKey) ? bindKey : "";
  if (!validKey && handlerIdx === undefined) return;
  let copiedText: string | undefined;
  let reqText: string | undefined;
  let openUrlStr: string | undefined;
  let shouldExpand = false;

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
    return outcome.stateChanged ? outcome.nextState : afterBind;
  });

  if (reqText) onRequest(reqText);
  if (openUrlStr) onOpenLink(openUrlStr);
  if (shouldExpand && isTileSize(env.size)) onExpand?.();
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
          visibleBudget={visibleBudget}
          localUi={localUi}
          onSetLocalUi={onSetLocalUi}
        />
      ))}
    </>
  );
}

function cirHoldsList(cir: CirPayload, nodeIdx: number, env: CirEnv): boolean {
  const node = cir.nodes[nodeIdx];
  if (!node || !cirWhen(cir, env, node)) return false;
  if (node.type === "List") {
    if (node.each) {
      const v = evalCirExpr(cir, node.each.listExpr, env).value;
      return Array.isArray(v) && v.length > 1;
    }
    if (Array.isArray(node.props?.items)) {
      return (node.props.items as unknown[]).length > 1;
    }
    const visible = (node.children ?? []).filter((idx) => {
      const child = cir.nodes[idx];
      return child && cirWhen(cir, env, child);
    });
    return visible.length > 1;
  }
  if (node.type === "Inset" || node.type === "Stack") {
    return (node.children ?? []).some((idx) => cirHoldsList(cir, idx, env));
  }
  return false;
}

const textIdentity = (val: string) => val;

function RenderCirNode(props: CirNodeProps) {
  const { cir, nodeIdx, nodePath, env, locale, timeZone, onOpenLink, visibleBudget } =
    props;
  if (!visibleBudget.has(nodePath)) return null;
  const node = cir.nodes[nodeIdx];
  if (!node || !cirWhen(cir, env, node)) return null;
  const p = node.props ?? {};
  const s = (raw: unknown) => cirStr(cir, env, raw);
  const n = (raw: unknown, fb = 0) => cirNum(cir, env, raw, fb);
  const viewState = toViewState(env.state);

  switch (node.type) {
    case "Match": {
      const target = node.cases?.[env.size] ?? node.cases?.default;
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

    case "Stack": {
      const gap = typeof p.gap === "string" ? p.gap : "md";
      const align = typeof p.align === "string" ? p.align : undefined;
      return (
        <div
          data-stack={!align || align === "stretch" || undefined}
          className={cx(
            "flex min-w-0 flex-col",
            isTileSize(env.size) && cirHoldsList(cir, nodeIdx, env) && "min-h-0",
            GAP[gap] ?? GAP.md,
            align === "center" && "items-center",
            align === "end" && "items-end",
            align === "start" && "items-start"
          )}
        >
          <CirChildren {...props} node={node} />
        </div>
      );
    }

    case "Row": {
      const gap = typeof p.gap === "string" ? p.gap : "md";
      const align = typeof p.align === "string" ? p.align : "center";
      const justify = typeof p.justify === "string" ? p.justify : undefined;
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
          <CirChildren {...props} node={node} />
        </div>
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
      const tone = p.tone as ViewTone | undefined;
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
      return (
        <DeclarativeMetric node={metricNode} text={textIdentity} size={env.size} />
      );
    }

    case "Badge":
      return (
        <StatusBadge
          part={{
            ...(p.tone ? { tone: p.tone as ViewTone } : {}),
            ...(p.status ? { status: p.status as ViewStatus } : {}),
          }}
          className="self-start"
        >
          {s(p.label ?? p.text)}
        </StatusBadge>
      );

    case "Progress": {
      const segments = Array.isArray(p.segments)
        ? (p.segments as Array<Record<string, unknown>>).map((seg) => ({
            label: s(seg?.label),
            value: n(seg?.value, 0),
            ...(seg?.valueText !== undefined ? { valueText: s(seg.valueText) } : {}),
            ...(seg?.tone ? { tone: seg.tone as ViewTone } : {}),
          }))
        : undefined;
      const progressNode: Extract<ViewNode, { type: "progress" }> = {
        type: "progress",
        ...(p.label !== undefined ? { label: s(p.label) } : {}),
        ...(p.value !== undefined ? { value: n(p.value, 0) } : {}),
        ...(typeof p.max === "number" ? { max: p.max } : {}),
        ...(p.valueText !== undefined ? { valueText: s(p.valueText) } : {}),
        ...(p.tone ? { tone: p.tone as ViewTone } : {}),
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
      const gaugeNode: Extract<ViewNode, { type: "gauge" }> = {
        type: "gauge",
        value: n(p.value, 0),
        ...(typeof p.min === "number" ? { min: p.min } : {}),
        ...(typeof p.max === "number" ? { max: p.max } : {}),
        ...(p.valueText !== undefined ? { valueText: s(p.valueText) } : {}),
        ...(p.label !== undefined ? { label: s(p.label) } : {}),
        ...(Array.isArray(p.ends) ? { ends: p.ends.map((e) => s(e)) } : {}),
        ...(p.style === "arc" || p.style === "ring" ? { style: p.style } : {}),
        ...(p.tone ? { tone: p.tone as ViewTone } : {}),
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
      return <DeclarativeTable node={tableNode} />;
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
        const kids = node.children ?? [];
        const beforeNode =
          kids[0] !== undefined ? (
            <RenderCirNode {...props} nodeIdx={kids[0]} nodePath={`${nodePath}.d0`} />
          ) : (
            <p className="m-0 text-sm text-secondary">{s(p.before)}</p>
          );
        const afterNode =
          kids[1] !== undefined ? (
            <RenderCirNode {...props} nodeIdx={kids[1]} nodePath={`${nodePath}.d1`} />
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
        <div className="flex">{control}</div>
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
      if (!cirShowsHandler(cir, node.onPress, env.size, props.onExpand)) return null;
      const variant = typeof p.variant === "string" ? p.variant : "secondary";
      return (
        <CirActionButton
          label={s(p.label)}
          className={cx("shrink-0", PILL[variant] ?? PILL.secondary)}
          onPress={() => invokeCirHandler(node.onPress, props)}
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

function CirGrid(props: CirNodeProps & { node: CirNode }) {
  const { cir, node, env } = props;
  const p = node.props ?? {};
  const cols = Math.min(
    8,
    Math.max(1, typeof p.cols === "number" ? Math.trunc(p.cols) : 2)
  );
  const kids = node.children ?? [];
  const shownNodes = kids
    .map((idx) => cir.nodes[idx])
    .filter((child): child is CirNode => Boolean(child && cirWhen(cir, env, child)));
  const wells = shownNodes.some((child) => child.type === "Inset");
  const tile = isTileSize(env.size);
  const room = (useContext(Room) - (cols - 1) * (wells ? 8 : 16)) / cols;
  const around = useContext(FigureCap);
  const cap = around || (cols >= 3 || (tile && wells) ? 24 : tile ? 36 : 30);
  const figures = shownNodes
    .flatMap((child) =>
      child.type === "Inset"
        ? (child.children ?? [])
            .map((idx) => cir.nodes[idx])
            .filter((c): c is CirNode => Boolean(c && cirWhen(cir, env, c)))
        : [child]
    )
    .filter((child) => child.type === "Metric")
    .map((child) => {
      const cp = child.props ?? {};
      const rv = cirVal(cir, env, cp.value);
      const val = typeof rv === "number" ? rv : cirToStr(rv);
      const unit = cp.unit !== undefined ? cirStr(cir, env, cp.unit) : "";
      const words = figureWords(val, unit);
      return figureSize(words.value, words.unit, room - (wells ? 16 : 0), cap);
    });
  const same = figures.length > 0 ? (Math.min(...figures) as FigureSize) : cap;
  const level = shownNodes.length > 1 && shownNodes.every((c) => c.type === "Metric");
  return (
    <div
      data-well={wells || undefined}
      className={cx(
        "grid min-w-0",
        wells
          ? cx(GAP[(p.gap as string) ?? "sm"], env.size === "large" && "shrink-0 grow")
          : cx("gap-x-xl", GAP[(p.gap as string) ?? "lg"])
      )}
      style={{ gridTemplateColumns: `repeat(${cols}, minmax(0, 1fr))` }}
    >
      <Room.Provider value={room}>
        <FigureCap.Provider value={same}>
          <Level.Provider value={level}>
            <CirChildren {...props} node={node} />
          </Level.Provider>
        </FigureCap.Provider>
      </Room.Provider>
    </div>
  );
}

const WELLS_OUT =
  "[&>[data-stack]>[data-well]]:-mx-md [&>[data-well]]:-mx-md [&>[data-well]]:w-[calc(100%+2*var(--spacing-md))]";
const CUT = "[&>[inert]]:invisible";

function useCut<T extends HTMLElement>(wraps: boolean) {
  const ref = useRef<T>(null);
  useLayoutEffect(() => {
    const column = ref.current;
    if (!column) return;
    const parts = Array.from(column.children);
    const mark = () => {
      const first = parts[0]?.getBoundingClientRect();
      for (const part of parts)
        part.toggleAttribute(
          "inert",
          wraps &&
            first !== undefined &&
            first.width > 0 &&
            part.getBoundingClientRect().left > first.left + first.width / 2
        );
    };
    mark();
    if (!wraps || typeof ResizeObserver === "undefined") return;
    const sizes = new ResizeObserver(mark);
    for (const box of [column, ...parts]) sizes.observe(box);
    return () => sizes.disconnect();
  });
  return ref;
}

function CirSurface(props: CirNodeProps & { node: CirNode }) {
  const { cir, node, env, locale, timeZone } = props;
  const p = node.props ?? {};
  const s = (raw: unknown) => cirStr(cir, env, raw);
  const tile = isTileSize(env.size);
  const regular = env.size === "regular";
  const compact = typeof p.density === "string" ? p.density === "compact" : tile;
  const observedAt =
    typeof p.observedAt === "string"
      ? p.observedAt
      : typeof cir.observedAt === "string"
        ? cir.observedAt
        : undefined;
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
  const status = p.status as ViewStatus | undefined;
  const surfacePart: { tone?: ViewTone; status?: ViewStatus } = {
    ...(p.tone ? { tone: p.tone as ViewTone } : {}),
    ...(status ? { status } : {}),
  };
  const tone = partTone(surfacePart);
  const people =
    regular || !Array.isArray(p.people) || p.people.length === 0
      ? undefined
      : p.people.map((person) => s(person));
  const icon = (p.icon ?? (node === cir.nodes[cir.root] ? cir.icon : undefined)) as
    | ViewIcon
    | undefined;
  const source =
    p.source !== undefined
      ? s(p.source)
      : cir.source && node === cir.nodes[cir.root]
        ? cir.source
        : undefined;
  const mark = icon ? (
    <ViewMark icon={icon} tone={tone} size={tile ? "tile" : "card"} />
  ) : null;
  const sided = Boolean(meta || badge || status || people);
  const foot = (source || observed) && !regular;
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
  const rawShown = kids.filter((idx) => {
    const child = cir.nodes[idx];
    return child && cirWhen(cir, env, child);
  });
  const unwrappedStack =
    !node.each && tile && rawShown.length === 1
      ? (() => {
          const only = cir.nodes[rawShown[0]!];
          if (
            only?.type === "Stack" &&
            !only.each &&
            only.when === undefined &&
            (!only.props?.align || only.props.align === "stretch")
          ) {
            return only.children ?? [];
          }
          return null;
        })()
      : null;
  const shown = unwrappedStack
    ? unwrappedStack.filter((idx) => {
        const c = cir.nodes[idx];
        return c && cirWhen(cir, env, c);
      })
    : rawShown;
  const wraps = tile && !shown.some((idx) => cirHoldsList(cir, idx, env));
  const cap =
    regular &&
    shown.length > 1 &&
    shown.some((idx) => {
      const child = cir.nodes[idx];
      return child?.type === "Metric" && child.props?.label !== undefined;
    })
      ? 30
      : 0;
  const body = useCut<HTMLDivElement>(wraps);
  return (
    <section
      className={cx(
        "flex min-w-0 flex-col border-[0.5px] border-primary bg-popup-secondary shadow-xs dark:inset-shadow-[0_0.5px_0_color-mix(in_srgb,var(--color-text-primary)_6%,transparent)]",
        tile
          ? "min-h-0 flex-1 gap-sm overflow-clip rounded-3xl p-[calc(var(--spacing-xl)-1px)]"
          : compact
            ? "gap-lg rounded-4xl p-xl"
            : "gap-xl rounded-4xl p-2xl"
      )}
      aria-label={title}
    >
      {tile && (mark || title || sided) ? (
        <header className="flex h-4 shrink-0 items-center gap-sm">
          {mark ? <span className="flex shrink-0 [&_svg]:size-4">{mark}</span> : null}
          {title ? (
            <h3 className="m-0 min-w-0 truncate text-xs font-semibold text-secondary">
              {title}
            </h3>
          ) : null}
          {sided ? (
            <div className="flex shrink-0 items-center gap-sm">{side}</div>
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
                "-mx-md min-h-0 flex-1 overflow-clip px-md",
                CUT,
                regular ? "gap-sm" : "gap-lg",
                !foot && "-mb-md pb-md [&>[data-well]:last-child]:-mb-md",
                wraps && "flex-wrap content-start gap-x-xl *:w-full"
              )
            : compact
              ? "gap-lg"
              : "gap-xl",
          regular && shown.length < 2 ? "justify-end-safe" : tile && "justify-between"
        )}
      >
        <Compact.Provider value={compact}>
          <FigureCap.Provider value={cap}>
            {unwrappedStack ? (
              unwrappedStack.map((idx, i) => (
                <RenderCirNode
                  key={`${idx}-${i}`}
                  {...props}
                  nodeIdx={idx}
                  nodePath={`${props.nodePath}.s${i}`}
                />
              ))
            ) : (
              <CirChildren {...props} node={node} />
            )}
          </FigureCap.Provider>
        </Compact.Provider>
      </div>
      {foot ? (
        <footer className="flex shrink-0 flex-wrap items-center justify-between gap-x-md gap-y-xxs text-xs text-quaternary">
          {source ? <span>{source}</span> : <span />}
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
        yields ? "min-h-0" : "[&>:only-child]:flex-1",
        rows ? (compact ? "py-xxs" : "py-xs") : compact ? "py-md" : "py-lg",
        GAP[(p.gap as string) ?? "sm"]
      )}
    >
      <FigureCap.Provider value={cap}>
        <Room.Provider value={room}>
          <CirChildren {...props} node={node} />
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

function CirList(props: CirNodeProps & { node: CirNode }) {
  const { cir, node, env, locale, timeZone } = props;
  const p = node.props ?? {};
  const marker = p.marker as "dot" | "bar" | "number" | undefined;
  const compact = useContext(Compact);
  const tile = isTileSize(env.size);
  const since = useSince(locale, timeZone, env.now);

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
    for (const rawItem of p.items as Array<Record<string, unknown>>) {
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
    for (const childIdx of node.children ?? []) {
      const child = cir.nodes[childIdx];
      if (child && cirWhen(cir, env, child)) {
        entries.push({ itemNode: child, itemEnv: env });
      }
    }
  }

  const yields = tile && entries.length > 1;
  const rowsRef = useCut<HTMLUListElement>(yields);

  return (
    <div className={cx("flex min-w-0 flex-col", yields ? "min-h-0" : "shrink-0")}>
      <ul
        ref={rowsRef}
        className={cx(
          "-mx-sm my-0 flex min-w-0 list-none flex-col p-0",
          yields && cx("min-h-0 flex-wrap content-start overflow-clip", CUT)
        )}
      >
        {entries.map(({ itemNode, itemEnv }, idx) => {
          const ip = itemNode.props ?? {};
          const s = (raw: unknown) => cirStr(cir, itemEnv, raw);
          const item: ViewListItem = {
            title: s(ip.title),
            ...(ip.subtitle !== undefined ? { subtitle: s(ip.subtitle) } : {}),
            ...(ip.lead !== undefined ? { lead: s(ip.lead) } : {}),
            ...(ip.icon ? { icon: ip.icon as ViewIcon } : {}),
            ...(ip.status ? { status: ip.status as ViewStatus } : {}),
            ...(Array.isArray(ip.people)
              ? { people: ip.people.map((person) => s(person)) }
              : {}),
            ...(ip.tone ? { tone: ip.tone as ViewTone } : {}),
            ...(ip.meta !== undefined ? { meta: s(ip.meta) } : {}),
            ...(typeof ip.at === "string" ? { at: ip.at } : {}),
            ...(ip.badge !== undefined ? { badge: s(ip.badge) } : {}),
          };
          const tone = partTone(item);
          const people = item.people ?? [];
          const { lead, numbered, endStatus, ...marks } = rowMarks(item, marker);
          const square = env.size === "regular";
          const endFaces = marks.endFaces && !(square && item.lead);
          const end = item.meta ?? since(item.at);
          const hasPress = cirShowsHandler(
            cir,
            itemNode.onPress,
            env.size,
            props.onExpand
          );
          const shape = cx(
            "flex min-w-0 items-start gap-md px-sm text-left",
            env.size === "regular" ? "py-xs" : compact ? "py-sm" : "py-md"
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
              {item.lead ? (
                <span className="flex h-(--text-sm--line-height) min-w-10 shrink-0 items-center text-xs text-tertiary tabular-nums">
                  {square ? spanStart(item.lead) : item.lead}
                </span>
              ) : null}
              {marker === "bar" ? (
                <span
                  aria-hidden
                  className="w-[3px] shrink-0 self-stretch rounded-full"
                  style={{
                    background: tone && tone !== "neutral" ? SVG_INK[tone] : ink(20),
                  }}
                />
              ) : null}
              {lead ? (
                <span className="flex h-(--text-sm--line-height) shrink-0 items-center [&_svg]:size-4">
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
              {end || item.badge || endStatus || endFaces ? (
                <span className="flex h-(--text-sm--line-height) shrink-0 items-center gap-sm text-xs text-tertiary">
                  {end}
                  {endFaces ? <Faces people={people} /> : null}
                  {item.badge ? (
                    <StatusBadge part={endStatus ? item : { tone: tone ?? "neutral" }}>
                      {item.badge}
                    </StatusBadge>
                  ) : endStatus ? (
                    <StatusGlyph status={item.status!} />
                  ) : null}
                </span>
              ) : null}
            </>
          );
          return (
            <li key={idx} className="w-full min-w-0 shrink-0">
              {idx > 0 ? <div className={cx("mx-sm border-t-[0.5px]", RULE)} /> : null}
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

const NUMERIC_CELL = /^[-+−]?[$€£¥]?\d[\d,.\s]*(%|[a-zA-Z°]{0,4})$/;

const alignClass = (a: string) =>
  a === "right" ? "text-right" : a === "center" ? "text-center" : "text-left";

function DeclarativeTable({ node }: { node: Extract<ViewNode, { type: "table" }> }) {
  const align = node.columns.map((_, col) => {
    const given = node.align?.[col];
    if (given) return given;
    if (col === 0 || node.rows.length === 0) return "left";
    return node.rows.every((row) => {
      const cell = row[col];
      const raw = cell !== null && typeof cell === "object" ? cell.text : cell;
      return (
        typeof raw === "number" || (typeof raw === "string" && NUMERIC_CELL.test(raw))
      );
    })
      ? "right"
      : "left";
  });
  return (
    <div className="w-full min-w-0 overflow-x-auto">
      <table className="w-full border-collapse text-sm">
        <thead>
          <tr>
            {node.columns.map((col, idx) => (
              <th
                key={idx}
                scope="col"
                className={cx(
                  "border-b-[0.5px] border-secondary pb-sm pr-lg text-xs font-medium text-tertiary wrap-normal last:pr-0",
                  alignClass(align[idx] ?? "left")
                )}
              >
                {col}
              </th>
            ))}
          </tr>
        </thead>
        <tbody>
          {node.rows.map((row, rIdx) => (
            <tr
              key={rIdx}
              className={cx(
                rIdx < node.rows.length - 1 && "border-b-[0.5px] border-secondary"
              )}
            >
              {row.map((cell, cIdx) => {
                const obj =
                  cell !== null && typeof cell === "object" ? cell : undefined;
                return (
                  <td
                    key={cIdx}
                    className={cx(
                      "py-sm pr-lg align-baseline last:pr-0",
                      alignClass(align[cIdx] ?? "left"),
                      cIdx === 0 ? "text-primary" : "text-secondary",
                      obj?.mono && "font-mono text-xs",
                      obj?.tone && obj.tone !== "neutral" && TONE_TEXT[obj.tone]
                    )}
                  >
                    <span className="inline-flex items-center gap-sm">
                      {cellText(cell)}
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
  );
}

const cirTabIdOf = (t: CirNode, i: number) =>
  typeof t.props?.id === "string" ? t.props.id : String(i);

function CirTabs(props: CirNodeProps & { node: CirNode }) {
  const { cir, node, nodePath, env, localUi, onSetLocalUi } = props;
  const p = node.props ?? {};
  const tabNodes = (node.children ?? [])
    .map((idx) => ({ idx, tab: cir.nodes[idx] }))
    .filter((entry): entry is { idx: number; tab: CirNode } => Boolean(entry.tab));
  const idOf = cirTabIdOf;
  const firstId = tabNodes[0] ? idOf(tabNodes[0].tab, 0) : "";
  const defaultId =
    typeof p.active === "string" &&
    tabNodes.some((entry, i) => idOf(entry.tab, i) === p.active)
      ? p.active
      : firstId;
  const localVal = localUi[nodePath];
  const localActive = typeof localVal === "string" ? localVal : defaultId;
  const bind = typeof p.bind === "string" ? p.bind : undefined;
  const boundRaw = bind ? env.state[bind] : undefined;
  const bound = typeof boundRaw === "string" ? boundRaw : undefined;
  const activeId =
    bound && tabNodes.some((entry, i) => idOf(entry.tab, i) === bound)
      ? bound
      : localActive;
  const activeEntry =
    tabNodes.find((entry, i) => idOf(entry.tab, i) === activeId) ?? tabNodes[0];

  return (
    <div className="flex min-w-0 flex-col gap-lg">
      <ButtonGroup
        variant="segmented"
        size="medium"
        aria-label={typeof p.id === "string" ? p.id : "Tabs"}
        className="self-start"
        items={tabNodes.map(({ tab }, i) => {
          const label = cirStr(cir, env, tab.props?.label);
          const badge =
            tab.props?.badge !== undefined ? cirStr(cir, env, tab.props.badge) : "";
          return { id: idOf(tab, i), label: badge ? `${label} ${badge}` : label };
        })}
        value={
          activeEntry ? idOf(activeEntry.tab, tabNodes.indexOf(activeEntry)) : firstId
        }
        onChange={(id) => {
          onSetLocalUi(nodePath, id);
          applyBindAndChange(bind ?? "", id, node.onChange, props);
        }}
      />
      {activeEntry ? (
        <div role="tabpanel" className="flex min-w-0 flex-col gap-lg">
          <CirChildren
            key={idOf(activeEntry.tab, tabNodes.indexOf(activeEntry))}
            {...props}
            nodePath={`${nodePath}.t${tabNodes.indexOf(activeEntry)}`}
            node={activeEntry.tab}
          />
        </div>
      ) : null}
    </div>
  );
}

function CirCollapse(props: CirNodeProps & { node: CirNode }) {
  const { cir, node, nodePath, env, localUi, onSetLocalUi } = props;
  const p = node.props ?? {};
  const localVal = localUi[nodePath];
  const localOpen = typeof localVal === "boolean" ? localVal : Boolean(p.open);
  const bind = typeof p.bind === "string" ? p.bind : undefined;
  const bound = bind ? env.state[bind] : undefined;
  const open = bound !== undefined ? cirToBool(bound) : localOpen;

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

const FIGURE_TYPE: Record<ReturnType<typeof figureSize>, string> = {
  36: "text-title-1",
  30: "text-display-sm",
  24: "text-title-2",
  20: "text-title-3",
  15: "text-md",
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
}: {
  node: Extract<ViewNode, { type: "metric" }>;
  text: TextOf;
  size: ViewSize;
}) {
  const tile = isTileSize(size);
  const { value, unit } = metricWords(node, text);
  const figure = figureSize(
    value,
    unit,
    useContext(Room),
    useContext(FigureCap) || (tile ? 36 : 30)
  );
  const level = useContext(Level);
  const delta = node.delta;
  const deltaInk =
    !delta || delta.direction === "flat"
      ? "text-tertiary"
      : (delta.good ?? delta.direction !== "down")
        ? "text-success-primary"
        : "text-error-primary";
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
            tile ? "truncate text-xs" : "line-clamp-2 text-sm"
          )}
        >
          {text(node.label)}
        </span>
      ) : null}
      <div className="flex min-w-0 items-baseline gap-xs">
        <span
          className={cx(
            "tracking-tight text-primary tabular-nums",
            tile ? "truncate font-medium" : "font-semibold",
            FIGURE_TYPE[figure]
          )}
        >
          {value}
        </span>
        {unit ? (
          <span
            className={cx(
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
            "flex items-center gap-x-sm gap-y-xxs pt-xxs text-xs text-tertiary",
            tile ? "whitespace-nowrap" : "flex-wrap"
          )}
        >
          {delta ? (
            <span
              className={cx(
                "rounded-full bg-[color-mix(in_srgb,currentColor_10%,transparent)] px-sm font-medium tabular-nums",
                deltaInk
              )}
            >
              {delta.direction === "down" ? "↓ " : delta.direction === "up" ? "↑ " : ""}
              {text(delta.value)}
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
                  aria-label={node.title ?? "Line chart"}
                >
                  <title>{node.title ?? "Line chart"}</title>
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
  if (long > 7) return "text-md";
  return long > 4 ? "text-title-3" : "text-title-2";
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
  const dense = useContext(FigureCap) !== 0 && useContext(Room) < 120;
  const hue = useHue(node.tone);
  const arc = node.style === "arc";
  const tile = isTileSize(size);
  const ends = node.ends?.length ? node.ends.map(text) : undefined;
  // A tile's ring with its ends is as tall as one without: 92 and their line.
  const ring = tile ? (ends ? 92 : 96) : 128;
  const d = dense ? (arc ? 80 : 64) : arc ? (tile ? 120 : 160) : ring;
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
        <div className="flex items-baseline justify-between gap-md text-sm">
          <span className="min-w-0 truncate text-secondary">
            {node.label ? text(node.label) : undefined}
          </span>
          <span className="shrink-0 font-medium text-primary">{valueText}</span>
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
              <span className="font-medium text-primary">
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
  const regular = size === "regular";
  const point = hue.toned ? hue.fill : "var(--dv-accent)";
  const x = (i: number) => (n === 1 ? 50 : (i / (n - 1)) * 100);
  const rows = dotRows(n);
  const cols = Math.ceil(n / rows);
  const labelClass = (i: number) =>
    i === mark ? "font-medium text-primary" : "text-tertiary";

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
          regular ? "min-h-4 flex-1" : isTileSize(size) ? "h-14" : "h-20"
        )}
      >
        {node.chart === "line" ? (
          <div className="absolute inset-x-1.5 inset-y-2.25">
            <svg
              viewBox="0 0 100 100"
              preserveAspectRatio="none"
              className="absolute inset-0 size-full overflow-visible"
              // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a drawing made of shapes, read out by its label.
              role="img"
              aria-label={node.title ?? names[0]?.name ?? "Line chart"}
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

  return (
    <figure
      className={cx(
        "m-0 flex min-w-0 flex-col gap-xs",
        regular && node.chart !== "dots" ? "min-h-9 flex-1" : "shrink-0"
      )}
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
