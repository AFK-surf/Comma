import {
  applyViewAction,
  chartDomain,
  chartTicks,
  dotRows,
  checkViewBudget,
  emphasisRuns,
  evaluateWhen,
  facePile,
  figureSize,
  figureWords,
  formatFigure,
  formatFiniteNumber,
  gaugePath,
  gaugeTall,
  iconTone,
  interpolateTemplate,
  isSafeHttpsUrl,
  monotonePath,
  isCurrencySign,
  isMicroChart,
  isSafeSvgShape,
  isTileSize,
  isTruthyScalar,
  levelFigures,
  liesUnderWords,
  microChart,
  parseViewBox,
  partTone,
  readState,
  resolveNumericValue,
  restoreState,
  rowMarks,
  sanitizeState,
  segmentShares,
  showsAction,
  stacksValues,
  stepNumber,
  textLines,
  tightUnit,
  tileParts,
  VIEW_ROOM,
  type DeclarativeUiPayload,
  type ViewAction,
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
import { useCommaMessages } from "@comma/i18n/react";
import { Avatar } from "@comma/ui/components/avatar";
import { Badge, type BadgeColor } from "@comma/ui/components/Badge";
import { Button, ButtonGroup } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { Collapse, CollapseContent } from "@comma/ui/components/collapse";
import {
  AirplaneIcon,
  ArrowUpRightIcon,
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
  createContext,
  useCallback,
  useContext,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ComponentType,
} from "react";
import { workspaceTint } from "../../TeamWorkspaceAvatar";

type Props = {
  payload: DeclarativeUiPayload;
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

/** An `icon`: a service's logo in its own colours, or a glyph in the part's tone. */
function ViewMark({ icon, tone }: { icon: ViewIcon; tone: ViewTone | undefined }) {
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

function parseSavedState(raw: string | null | undefined): ViewState | undefined {
  if (!raw) return undefined;
  try {
    return sanitizeState(JSON.parse(raw));
  } catch {
    return undefined;
  }
}

export function DeclarativeUiView({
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
  const budget = useMemo(() => checkViewBudget(payload.view), [payload.view]);
  const onErrorRef = useRef(onError);
  onErrorRef.current = onError;
  const onSaveRef = useRef(onSaveState);
  onSaveRef.current = onSaveState;

  useEffect(() => {
    if (!budget.ok) onErrorRef.current(budget.reason);
  }, [budget]);

  // The view's own `state` under what was answered or kept: a view written anew over
  // the same saved state keeps the answers, and each control its element.
  const base = useMemo(() => sanitizeState(payload.state), [payload.state]);
  const [held, setState] = useState<ViewState>(
    () => parseSavedState(savedStateJson) ?? {}
  );
  const state = useMemo(() => restoreState(base, held), [base, held]);
  const stateRef = useRef(state);
  stateRef.current = state;
  // Saves this view sent whose echo has not come back yet, oldest first.
  const sent = useRef<string[]>([]);
  const settle = useRef<CancelUiTimer | undefined>(undefined);

  const flush = useCallback(() => {
    settle.current?.();
    settle.current = undefined;
    const text = JSON.stringify(stateRef.current);
    sent.current = [...sent.current.slice(-15), text];
    onSaveRef.current(stateRef.current);
  }, []);

  // What another window saved, or what was kept from before. This view's own
  // saves come back here too: those, and any older one still on its way, are
  // already shown or overtaken, so they never pull the view back.
  useEffect(() => {
    if (!savedStateJson) return;
    const own = sent.current.indexOf(savedStateJson);
    if (own >= 0) {
      sent.current = sent.current.slice(own + 1);
      return;
    }
    if (savedStateJson === JSON.stringify(stateRef.current)) return;
    const restored = parseSavedState(savedStateJson);
    if (!restored) return;
    const next = { ...stateRef.current, ...restored };
    stateRef.current = next;
    setState(next);
  }, [savedStateJson]);

  // A change still settling is saved when the view goes.
  useEffect(() => () => (settle.current ? flush() : undefined), [flush]);

  const updateState = useCallback(
    (updater: (prev: ViewState) => ViewState) => {
      const prev = stateRef.current;
      const next = updater(prev);
      if (next === prev) return;
      stateRef.current = next;
      setState(next);
      settle.current?.();
      settle.current = uiClock.after(SAVE_SETTLE_MS, flush);
    },
    [flush]
  );

  if (!budget.ok) return null;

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
            <RenderNode
              node={payload.view}
              state={state}
              size={size}
              locale={locale}
              timeZone={timeZone}
              onUpdateState={updateState}
              onRequest={onRequest}
              onOpenLink={onOpenLink}
              onExpand={onExpand}
            />
          </Room.Provider>
        </Compact.Provider>
      </Themed.Provider>
    </div>
  );
}

type NodeProps = {
  node: ViewNode;
  state: ViewState;
  size: ViewSize;
  locale: string;
  timeZone?: string | undefined;
  onUpdateState: (updater: (prev: ViewState) => ViewState) => void;
  onRequest: (proposal: string) => void;
  onOpenLink: (url: string) => void;
  onExpand?: (() => void) | undefined;
};

/** Carries out an action; undefined where it has nowhere to go here. */
function runAction(
  action: ViewAction | undefined,
  { state, size, onUpdateState, onRequest, onOpenLink, onExpand }: NodeProps
): (() => void) | undefined {
  if (!action || !showsAction(action, size) || ("expand" in action && !onExpand))
    return undefined;
  return () => {
    const outcome = applyViewAction(action, state);
    if (outcome.stateChanged) onUpdateState(() => outcome.nextState);
    if (outcome.request) onRequest(outcome.request);
    if (outcome.openUrl) onOpenLink(outcome.openUrl);
    if (outcome.expand) onExpand?.();
  };
}

function Children(props: NodeProps & { nodes: readonly ViewNode[] }) {
  const { nodes, ...rest } = props;
  return (
    <>
      {nodes.map((child, idx) => (
        <RenderNode key={idx} {...rest} node={child} />
      ))}
    </>
  );
}

function RenderNode(props: NodeProps) {
  const { node, state, size, onUpdateState, onOpenLink } = props;
  if (!evaluateWhen(node.when, state, size)) return null;
  const text = (template: string) => interpolateTemplate(template, state);

  switch (node.type) {
    case "stack":
      return (
        <div
          data-stack={!node.align || node.align === "stretch" || undefined}
          className={cx(
            "flex min-w-0 flex-col",
            isTileSize(size) && holdsList(node, state, size) && "min-h-0",
            GAP[node.gap ?? "md"],
            node.align === "center" && "items-center",
            node.align === "end" && "items-end",
            node.align === "start" && "items-start"
          )}
        >
          <Children {...props} nodes={node.children} />
        </div>
      );

    case "row":
      return (
        <div
          className={cx(
            "flex min-w-0 flex-row",
            GAP[node.gap ?? "md"],
            node.wrap === false ? "flex-nowrap" : "flex-wrap",
            node.align === "start"
              ? "items-start"
              : node.align === "end"
                ? "items-end"
                : "items-center",
            node.justify === "between" && "justify-between",
            node.justify === "end" && "justify-end"
          )}
        >
          <Children {...props} nodes={node.children} />
        </div>
      );

    case "grid":
      return <DeclarativeGrid {...props} node={node} />;

    case "surface":
      return <DeclarativeSurface {...props} node={node} />;

    case "inset":
      return <DeclarativeInset {...props} node={node} />;

    case "list":
      return <DeclarativeList {...props} node={node} />;

    case "divider":
      return <hr className={cx("m-0 border-0 border-t-[0.5px]", RULE)} />;

    case "text": {
      const role =
        node.role === "title"
          ? "text-md font-semibold text-primary"
          : node.role === "heading"
            ? "text-sm font-semibold text-primary"
            : node.role === "label"
              ? LABEL
              : node.role === "caption"
                ? "text-xs text-tertiary"
                : node.role === "mono"
                  ? "font-mono text-xs text-secondary"
                  : "text-sm text-secondary";
      const lines = textLines(node.lines, size);
      const words = text(node.text);
      return (
        <p
          className={cx(
            "m-0 shrink-0 whitespace-pre-wrap break-words",
            lines ? CLAMP[lines] : undefined,
            role,
            node.bold && "font-semibold text-primary",
            node.tone && node.tone !== "neutral" && TONE_TEXT[node.tone],
            node.muted && "text-tertiary"
          )}
        >
          {node.emphasis
            ? emphasisRuns(words, node.emphasis.map(text)).map((run, idx) =>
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

    case "metric":
      return <DeclarativeMetric node={node} text={text} size={size} />;

    case "badge":
      return (
        <StatusBadge part={node} className="self-start">
          {text(node.label)}
        </StatusBadge>
      );

    case "progress":
      return <DeclarativeProgress node={node} state={state} size={size} text={text} />;

    case "gauge":
      return <DeclarativeGauge node={node} state={state} size={size} text={text} />;

    case "kv": {
      const tile = isTileSize(size);
      const stacked = !tile && stacksValues(node.items);
      return (
        <dl className="m-0 flex min-w-0 shrink-0 flex-col">
          {node.items.map((item, idx) => (
            <div
              key={idx}
              className={cx(
                stacked
                  ? "flex flex-col gap-xxs"
                  : "flex items-baseline justify-between gap-lg",
                tile ? "py-xs" : "py-md",
                idx > 0 && cx("border-t-[0.5px]", RULE),
                idx === 0 && "pt-xs",
                idx === node.items.length - 1 && "pb-xs"
              )}
            >
              <dt
                className={cx(
                  "min-w-0 text-tertiary",
                  stacked ? "text-xs" : "text-sm",
                  tile && "truncate"
                )}
              >
                {text(item.label)}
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
                    : text(item.value)}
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

    case "table":
      return <DeclarativeTable node={node} state={state} />;

    case "chart":
      return isMicroChart(node, size) ? (
        <DeclarativeMicroChart node={node} size={size} />
      ) : (
        <DeclarativeChart node={node} />
      );

    case "tabs":
      return <DeclarativeTabs {...props} node={node} />;

    case "collapse":
      return <DeclarativeCollapse {...props} node={node} />;

    case "toggle": {
      const checked = isTruthyScalar(readState(state, node.bind));
      const key = node.bind;
      const change = (next: boolean) =>
        onUpdateState((prev) => ({ ...prev, [key]: next }));
      return node.style === "check" ? (
        <Checkbox
          size="sm"
          label={text(node.label)}
          {...(node.note ? { hint: text(node.note) } : {})}
          checked={checked}
          onChange={(e) => change(e.target.checked)}
        />
      ) : (
        <Toggle
          size="sm"
          label={text(node.label)}
          {...(node.note ? { hint: text(node.note) } : {})}
          checked={checked}
          onChange={(e) => change(e.target.checked)}
        />
      );
    }

    case "slider": {
      const raw = readState(state, node.bind);
      const num = typeof raw === "number" ? raw : Number(raw);
      const current = Number.isFinite(num)
        ? Math.max(node.min, Math.min(node.max, num))
        : node.min;
      const step = typeof node.step === "number" && node.step > 0 ? node.step : 1;
      const key = node.bind;
      const label = text(node.label);
      return (
        <div className="flex min-w-0 flex-col">
          <div className="flex items-baseline justify-between gap-md text-sm">
            <span className="text-secondary">{label}</span>
            <span className="font-medium text-primary">
              {formatFiniteNumber(current)}
              {node.unit ? (
                <span className="ml-xs text-tertiary">{node.unit}</span>
              ) : null}
            </span>
          </div>
          <Slider
            className="w-full"
            min={node.min}
            max={node.max}
            step={step}
            value={current}
            ariaLabel={label}
            formatValue={formatFiniteNumber}
            onValueChange={(next) => {
              if (Number.isFinite(next))
                onUpdateState((prev) => ({ ...prev, [key]: next }));
            }}
          />
        </div>
      );
    }

    case "stepper": {
      const raw = readState(state, node.bind);
      const num = typeof raw === "number" ? raw : Number(raw);
      const current = Number.isFinite(num)
        ? Math.max(node.min, Math.min(node.max, num))
        : node.min;
      const step = typeof node.step === "number" && node.step > 0 ? node.step : 1;
      const key = node.bind;
      const label = text(node.label);
      const move = (by: number) =>
        onUpdateState((prev) => {
          const prevRaw = readState(prev, key);
          const from = typeof prevRaw === "number" ? prevRaw : current;
          const next = stepNumber(from, by, node.min, node.max);
          return next === prevRaw ? prev : { ...prev, [key]: next };
        });
      // On the widget's face: the label, then two round tactile keys around the
      // figure, `−` soft and `+` solid in the ink. Pion: `stepper`.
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
              disabled={current <= node.min}
              onPress={() => move(-step)}
            />
            <output
              aria-live="polite"
              className="flex min-w-12 items-baseline justify-center gap-xxs text-title-3 font-semibold text-primary tabular-nums"
            >
              {formatFiniteNumber(current)}
              {node.unit ? (
                <span className="text-sm font-normal text-tertiary">{node.unit}</span>
              ) : null}
            </output>
            <Button
              hierarchy="secondary-gray"
              size="medium"
              iconOnly
              className={cx(keyShape, PILL.primary, "px-0")}
              iconLeading={<PlusIcon aria-hidden />}
              aria-label={`${label} +`}
              disabled={current >= node.max}
              onPress={() => move(step)}
            />
          </div>
        </div>
      );
    }

    case "segmented": {
      const raw = readState(state, node.bind);
      const value =
        typeof raw === "string" && node.options.some((o) => o.value === raw)
          ? raw
          : // (an empty answer is one not given yet: nothing is chosen)
            raw === ""
            ? ""
            : (node.options[0]?.value ?? "");
      const key = node.bind;
      const control = (
        <ButtonGroup
          variant="segmented"
          shape="pill"
          size="medium"
          aria-label={node.label ? text(node.label) : key}
          items={node.options.map((o) => ({ id: o.value, label: text(o.label) }))}
          value={value}
          onChange={(id) => onUpdateState((prev) => ({ ...prev, [key]: id }))}
        />
      );
      return node.label ? (
        <div className="flex min-w-0 flex-wrap items-center justify-between gap-md">
          <span className="text-sm text-secondary">{text(node.label)}</span>
          {control}
        </div>
      ) : (
        <div className="flex">{control}</div>
      );
    }

    case "diff":
      return <DeclarativeDiff node={node} text={text} />;

    case "range_bar":
      return <DeclarativeRangeBar node={node} text={text} />;

    case "svg": {
      const box = parseViewBox(node.viewBox);
      if (!box) return null;
      return (
        <div>
          <svg
            viewBox={box.join(" ")}
            // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a drawing made of shapes, read out by its label.
            role="img"
            aria-label={node.ariaLabel}
            className="h-auto max-h-72 w-full overflow-visible"
            style={{ aspectRatio: `${box[2]} / ${box[3]}` }}
          >
            {node.shapes
              .slice(0, 64)
              .filter(isSafeSvgShape)
              .map((shape, idx) => {
                const shapeInk = SVG_INK[shape.tone ?? "neutral"]!;
                const paint = {
                  fill: liesUnderWords(shape, node.shapes)
                    ? thin(shapeInk, 10)
                    : shape.fill || shape.type === "text"
                      ? shapeInk
                      : "none",
                  stroke: shape.fill || shape.type === "text" ? "none" : shapeInk,
                  strokeWidth: shape.strokeWidth ?? 1.5,
                  strokeDasharray: shape.dash ? "4 3" : undefined,
                  strokeLinecap: "round" as const,
                  strokeLinejoin: "round" as const,
                  vectorEffect: "non-scaling-stroke",
                  opacity: shape.opacity,
                };
                switch (shape.type) {
                  case "path":
                    return <path key={idx} d={shape.d} {...paint} />;
                  case "circle":
                    return (
                      <circle
                        key={idx}
                        cx={shape.cx}
                        cy={shape.cy}
                        r={shape.r}
                        {...paint}
                      />
                    );
                  case "line":
                    return (
                      <line
                        key={idx}
                        x1={shape.x1}
                        y1={shape.y1}
                        x2={shape.x2}
                        y2={shape.y2}
                        {...paint}
                      />
                    );
                  case "rect":
                    return (
                      <rect
                        key={idx}
                        x={shape.x}
                        y={shape.y}
                        width={shape.width}
                        height={shape.height}
                        rx={shape.rx}
                        {...paint}
                      />
                    );
                  case "polyline":
                    return <polyline key={idx} points={shape.points} {...paint} />;
                  case "polygon":
                    return <polygon key={idx} points={shape.points} {...paint} />;
                  case "text":
                    return (
                      <text
                        key={idx}
                        x={shape.x}
                        y={shape.y}
                        textAnchor={shape.anchor ?? "start"}
                        fontSize={shape.size ?? 10}
                        fill={shapeInk}
                        opacity={shape.opacity}
                        className="font-sans tabular-nums"
                      >
                        {shape.text}
                      </text>
                    );
                }
              })}
          </svg>
        </div>
      );
    }

    case "button": {
      const press = runAction(node.action, props);
      return press ? (
        <Button
          hierarchy="secondary-gray"
          size="medium"
          className={cx(
            "shrink-0",
            PILL[node.variant ?? "secondary"] ?? PILL.secondary
          )}
          onPress={press}
        >
          {text(node.label)}
        </Button>
      ) : null;
    }

    case "link": {
      if (!isSafeHttpsUrl(node.href)) return null;
      const href = node.href;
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
            <span className="text-sm font-medium">{text(node.label)}</span>
            {node.detail ? (
              <span className="text-xs text-tertiary">{text(node.detail)}</span>
            ) : null}
          </span>
          <ArrowUpRightIcon
            aria-hidden
            className="size-4 shrink-0 text-fg-quaternary"
          />
        </a>
      );
    }

    default: {
      // Forward-compatible graceful fallback for unknown future node types.
      const unknown = node as { children?: ViewNode[] };
      return Array.isArray(unknown.children) ? (
        <div className="flex min-w-0 flex-col gap-md">
          <Children {...props} nodes={unknown.children} />
        </div>
      ) : null;
    }
  }
}

function DeclarativeGrid(
  props: NodeProps & { node: Extract<ViewNode, { type: "grid" }> }
) {
  const { node, state, size } = props;
  const cols = Math.min(4, Math.max(1, node.cols ?? 2));
  const seen = (child: ViewNode) => evaluateWhen(child.when, state, size);
  const shown = node.children.filter(seen);
  // Tiles of insets stand as close on both axes, and share a tile's spare height.
  const wells = shown.some((child) => child.type === "inset");
  const tile = isTileSize(size);
  const room = (useContext(Room) - (cols - 1) * (wells ? 8 : 16)) / cols;
  const around = useContext(FigureCap);
  const cap = around || (cols >= 3 || (tile && wells) ? 24 : tile ? 36 : 30);
  // Figures side by side are one size: the one the longest of them takes.
  const figures = shown
    .flatMap((child) =>
      child.type === "inset" ? child.children.filter(seen) : [child]
    )
    .filter((child) => child.type === "metric")
    .map((child) => {
      const { value, unit } = metricWords(child, (template) =>
        interpolateTemplate(template, state)
      );
      return figureSize(value, unit, room - (wells ? 16 : 0), cap);
    });
  const same = figures.length > 0 ? (Math.min(...figures) as FigureSize) : cap;
  const level = levelFigures(node.children, seen);
  return (
    <div
      data-well={wells || undefined}
      className={cx(
        "grid min-w-0",
        wells
          ? cx(GAP[node.gap ?? "sm"], size === "large" && "shrink-0 grow")
          : cx("gap-x-xl", GAP[node.gap ?? "lg"])
      )}
      style={{ gridTemplateColumns: `repeat(${cols}, minmax(0, 1fr))` }}
    >
      <Room.Provider value={room}>
        <FigureCap.Provider value={same}>
          <Level.Provider value={level}>
            <Children {...props} nodes={node.children} />
          </Level.Provider>
        </FigureCap.Provider>
      </Room.Provider>
    </div>
  );
}

/** Sub-cards straight in the body stand out toward the edge, their words under the head's. */
const WELLS_OUT =
  "[&>[data-stack]>[data-well]]:-mx-md [&>[data-well]]:-mx-md [&>[data-well]]:w-[calc(100%+2*var(--spacing-md))]";

/** What `useCut` put out of reach is out of sight too. */
const CUT = "[&>[inert]]:invisible";

/**
 * A tile's column that wraps what it has no room for into a next column, out of
 * the clip. What stands there takes no focus and no press: a control nobody sees
 * is no control. Laid out sizes say which, so it looks after each render and
 * each change of size.
 */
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

/**
 * The widget's one frame. In a tile it is the tile: its title is one quiet line
 * with its icon at the end. `regular` fills the host's square, its first part
 * at the top and its last at the foot; `large` is as tall as what it holds,
 * within the host's bounds. Pion: `duv_surface_node`.
 */
function DeclarativeSurface(
  props: NodeProps & { node: Extract<ViewNode, { type: "surface" }> }
) {
  const { node, state, size, locale, timeZone } = props;
  const text = (template: string) => interpolateTemplate(template, state);
  const tile = isTileSize(size);
  const regular = size === "regular";
  const compact = node.density ? node.density === "compact" : tile;
  const observed = formatObservedAt(node.observedAt, locale, timeZone);
  const subtitle = tile ? undefined : node.subtitle;
  const meta = regular ? undefined : node.meta;
  const badge = regular ? undefined : node.badge;
  const tone = partTone(node);
  const people = regular || !node.people?.length ? undefined : node.people;
  const mark = node.icon ? <ViewMark icon={node.icon} tone={tone} /> : null;
  const sided = Boolean(meta || badge || node.status || people);
  const foot = (node.source || observed) && !regular;
  const side = (
    <>
      {meta ? <span className="text-xs text-tertiary">{text(meta)}</span> : null}
      {badge ? (
        <StatusBadge part={node}>{text(badge)}</StatusBadge>
      ) : node.status ? (
        <StatusGlyph status={node.status} />
      ) : null}
      {people ? <Faces people={people.map(text)} /> : null}
    </>
  );
  const parts = tile ? tileParts(node.children, size) : node.children;
  const shown = parts.filter((child) => evaluateWhen(child.when, state, size));
  const wraps = tile && !shown.some((child) => holdsList(child, state, size));
  // A figure under a label of its own leaves the square's other part its room.
  const cap =
    regular &&
    shown.length > 1 &&
    shown.some((child) => child.type === "metric" && child.label)
      ? 30
      : 0;
  const body = useCut<HTMLDivElement>(wraps);
  return (
    <section
      className={cx(
        "flex min-w-0 flex-col border-[0.5px] border-primary bg-popup-secondary shadow-xs dark:inset-shadow-[0_0.5px_0_color-mix(in_srgb,var(--color-text-primary)_6%,transparent)]",
        tile
          ? // (the hairline counts in the padding: a tile holds as much here as in Pion)
            "min-h-0 flex-1 gap-sm overflow-clip rounded-3xl p-[calc(var(--spacing-xl)-1px)]"
          : compact
            ? "gap-lg rounded-4xl p-xl"
            : "gap-xl rounded-4xl p-2xl"
      )}
      aria-label={node.title}
    >
      {tile && (mark || node.title || sided) ? (
        // (as tall as its line whatever stands in it, so heads side by side line up)
        <header className="flex h-4 shrink-0 items-center justify-between gap-sm">
          <h3 className={cx("m-0 min-w-0 truncate", LABEL)}>
            {node.title ? text(node.title) : null}
          </h3>
          <div className="flex shrink-0 items-center gap-sm">
            {side}
            {mark ? <span className="flex [&_svg]:size-4">{mark}</span> : null}
          </div>
        </header>
      ) : null}
      {!tile && (mark || node.title || subtitle || sided) ? (
        <header className="flex shrink-0 items-start justify-between gap-md">
          <div className="flex min-w-0 gap-md">
            {mark ? (
              <span className="flex h-(--text-title-3--line-height) shrink-0 items-center [&_svg]:size-5">
                {mark}
              </span>
            ) : null}
            <div className="flex min-w-0 flex-col gap-xxs">
              {node.title ? (
                <h3 className="m-0 text-title-3 font-semibold tracking-tight text-primary">
                  {text(node.title)}
                </h3>
              ) : null}
              {subtitle ? (
                <p className="m-0 text-sm text-tertiary">{text(subtitle)}</p>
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
                // (a sub-card and a pressable row's ground reach past the words)
                "-mx-md min-h-0 flex-1 overflow-clip px-md",
                CUT,
                regular ? "gap-sm" : "gap-lg",
                !foot && "-mb-md pb-md [&>[data-well]:last-child]:-mb-md",
                // What the tile has no room for goes whole: past the first column.
                wraps && "flex-wrap content-start *:w-full"
              )
            : compact
              ? "gap-lg"
              : "gap-xl",
          regular && shown.length < 2 ? "justify-end-safe" : tile && "justify-between"
        )}
      >
        <Compact.Provider value={compact}>
          <FigureCap.Provider value={cap}>
            <Children {...props} nodes={parts} />
          </FigureCap.Provider>
        </Compact.Provider>
      </div>
      {foot ? (
        <footer className="flex shrink-0 flex-wrap items-center justify-between gap-x-md gap-y-xxs text-xs text-quaternary">
          {node.source ? <span>{text(node.source)}</span> : <span />}
          {observed ? <time dateTime={node.observedAt}>{observed}</time> : null}
        </footer>
      ) : null}
    </section>
  );
}

/**
 * Whether a list of several rows stands in it: in a tile it gives way, and the
 * list drops the rows it has no room for. One row stands whole.
 */
function holdsList(node: ViewNode, state: ViewState, size: ViewSize): boolean {
  if (!evaluateWhen(node.when, state, size)) return false;
  return (
    (node.type === "list" &&
      node.items.filter((item) => evaluateWhen(item.when, state, size)).length > 1) ||
    ((node.type === "inset" || node.type === "stack") &&
      node.children.some((child) => holdsList(child, state, size)))
  );
}

/**
 * A sub-card on the surface, its corner running along the frame's own: a well
 * of faint ink. Pion: `inset`.
 */
function DeclarativeInset(
  props: NodeProps & { node: Extract<ViewNode, { type: "inset" }> }
) {
  const { node, state, size } = props;
  const compact = useContext(Compact);
  const cap = useContext(FigureCap) || (isTileSize(size) ? 24 : 0);
  const room = useContext(Room) - 16;
  const yields = isTileSize(size) && holdsList(node, state, size);
  // A list's rows bring their own room.
  const rows = node.children.length === 1 && node.children[0]!.type === "list";
  return (
    <div
      data-well
      className={cx(
        "flex min-w-0 flex-col rounded-xl bg-[color-mix(in_srgb,var(--color-text-primary)_5%,transparent)] px-md",
        yields ? "min-h-0" : "[&>:only-child]:flex-1",
        rows ? (compact ? "py-xxs" : "py-xs") : compact ? "py-md" : "py-lg",
        GAP[node.gap ?? "sm"]
      )}
    >
      <FigureCap.Provider value={cap}>
        <Room.Provider value={room}>
          <Children {...props} nodes={node.children} />
        </Room.Provider>
      </FigureCap.Provider>
    </div>
  );
}

/** How long ago `iso` was, as the app's rows say it; a time ahead is a date. */
function useSince(locale: string, timeZone: string | undefined) {
  const messages = useCommaMessages();
  return (iso: string | undefined): string | undefined => {
    const ms = iso ? Date.parse(iso) : Number.NaN;
    if (!Number.isFinite(ms)) return undefined;
    const seconds = Math.round((uiClock.now() - ms) / 1000);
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

/** The time a span of time starts at, all the square has width for. */
const spanStart = (lead: string) =>
  /^(\d{1,2}:\d{2})\s*[-–—~～至]/.exec(lead)?.[1] ?? lead;

/**
 * Things of one kind, a row each: one mark that leads it (`rowMarks`), the title
 * over a quiet line, and a short text, time, faces or badge at its end. A row with an
 * action is a button as wide as the list. Pion: `duv_list_node`.
 */
function DeclarativeList(
  props: NodeProps & { node: Extract<ViewNode, { type: "list" }> }
) {
  const { node, state, size, locale, timeZone } = props;
  const text = (template: string) => interpolateTemplate(template, state);
  const compact = useContext(Compact);
  const tile = isTileSize(size);
  const since = useSince(locale, timeZone);
  const items = node.items.filter((item) => evaluateWhen(item.when, state, size));
  const yields = tile && items.length > 1;
  const rows = useCut<HTMLUListElement>(yields);
  const row = (item: ViewListItem, idx: number) => {
    const tone = partTone(item);
    const people = item.people?.map(text) ?? [];
    const { lead, numbered, endStatus, ...marks } = rowMarks(item, node.marker);
    // Beside a time the square has width for the title alone: the faces wait for
    // a larger size.
    const square = size === "regular";
    const endFaces = marks.endFaces && !(square && item.lead);
    const end = item.meta ? text(item.meta) : since(item.at);
    return (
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
            {square ? spanStart(text(item.lead)) : text(item.lead)}
          </span>
        ) : null}
        {node.marker === "bar" ? (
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
              // (a step said in one sentence is read, not scanned)
              node.marker === "number" && !item.subtitle ? undefined : "font-medium",
              compact && "line-clamp-1"
            )}
          >
            {text(item.title)}
          </span>
          {item.subtitle ? (
            <span
              className={cx(
                "text-xs text-tertiary",
                compact ? "truncate" : "break-words"
              )}
            >
              {text(item.subtitle)}
            </span>
          ) : null}
        </span>
        {end || item.badge || endStatus || endFaces ? (
          <span className="flex h-(--text-sm--line-height) shrink-0 items-center gap-sm text-xs text-tertiary">
            {end}
            {endFaces ? <Faces people={people} /> : null}
            {item.badge ? (
              <StatusBadge part={endStatus ? item : { tone: tone ?? "neutral" }}>
                {text(item.badge)}
              </StatusBadge>
            ) : endStatus ? (
              <StatusGlyph status={item.status!} />
            ) : null}
          </span>
        ) : null}
      </>
    );
  };
  return (
    <div className={cx("flex min-w-0 flex-col", yields ? "min-h-0" : "shrink-0")}>
      <ul
        ref={rows}
        className={cx(
          "-mx-sm my-0 flex min-w-0 list-none flex-col p-0",
          // A row a tile has no room for goes whole: past the first column.
          yields && cx("min-h-0 flex-wrap content-start overflow-clip", CUT)
        )}
      >
        {items.map((item, idx) => {
          const press = runAction(item.action, props);
          const shape = cx(
            "flex min-w-0 items-start gap-md px-sm text-left",
            size === "regular" ? "py-xs" : compact ? "py-sm" : "py-md"
          );
          return (
            <li key={idx} className="w-full min-w-0 shrink-0">
              {idx > 0 ? <div className={cx("mx-sm border-t-[0.5px]", RULE)} /> : null}
              {press ? (
                <button
                  type="button"
                  onClick={press}
                  className={cx(
                    shape,
                    "w-full cursor-pointer rounded-sm border-0 bg-transparent hover:bg-[color-mix(in_srgb,var(--color-text-primary)_5%,transparent)]"
                  )}
                >
                  {row(item, idx)}
                </button>
              ) : (
                <div className={shape}>{row(item, idx)}</div>
              )}
            </li>
          );
        })}
      </ul>
    </div>
  );
}

function cellText(cell: ViewTableCell, state: ViewState): string {
  if (cell === null) return "—";
  if (typeof cell === "object") return interpolateTemplate(cell.text, state);
  if (typeof cell === "number") return formatFiniteNumber(cell);
  if (typeof cell === "boolean") return String(cell);
  return interpolateTemplate(cell, state);
}

const NUMERIC_CELL = /^[-+−]?[$€£¥]?\d[\d,.\s]*(%|[a-zA-Z°]{0,4})$/;

const alignClass = (a: string) =>
  a === "right" ? "text-right" : a === "center" ? "text-center" : "text-left";

function DeclarativeTable({
  node,
  state,
}: {
  node: Extract<ViewNode, { type: "table" }>;
  state: ViewState;
}) {
  // A column of figures lines up on the right unless the author aligns it.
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
                {interpolateTemplate(col, state)}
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
                      {cellText(cell, state)}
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

function DeclarativeTabs(
  props: NodeProps & { node: Extract<ViewNode, { type: "tabs" }> }
) {
  const { node, state, onUpdateState } = props;
  const firstId = node.items[0]?.id ?? "";
  const defaultId =
    node.active && node.items.some((it) => it.id === node.active)
      ? node.active
      : firstId;
  const [localActive, setLocalActive] = useState(defaultId);
  const boundRaw = node.bind ? readState(state, node.bind) : undefined;
  const bound = typeof boundRaw === "string" ? boundRaw : undefined;
  const activeId =
    bound && node.items.some((it) => it.id === bound) ? bound : localActive;
  const activeTab = node.items.find((it) => it.id === activeId) ?? node.items[0];

  return (
    <div className="flex min-w-0 flex-col gap-lg">
      <ButtonGroup
        variant="segmented"
        size="medium"
        aria-label={node.id}
        className="self-start"
        items={node.items.map((item) => ({
          id: item.id,
          label: `${interpolateTemplate(item.label, state)}${item.badge ? ` ${item.badge}` : ""}`,
        }))}
        value={activeTab?.id ?? firstId}
        onChange={(id) => {
          setLocalActive(id);
          if (node.bind) {
            const key = node.bind;
            onUpdateState((prev) => ({ ...prev, [key]: id }));
          }
        }}
      />
      {activeTab ? (
        <div role="tabpanel" className="flex min-w-0 flex-col gap-lg">
          <Children key={activeTab.id} {...props} nodes={activeTab.body} />
        </div>
      ) : null}
    </div>
  );
}

function DeclarativeCollapse(
  props: NodeProps & { node: Extract<ViewNode, { type: "collapse" }> }
) {
  const { node, state, onUpdateState } = props;
  const [localOpen, setLocalOpen] = useState(Boolean(node.open));
  const bound = node.bind ? readState(state, node.bind) : undefined;
  const open = bound !== undefined ? isTruthyScalar(bound) : localOpen;

  return (
    <Collapse open={open} className="flex min-w-0 flex-col">
      <button
        type="button"
        aria-expanded={open}
        onClick={() => {
          const next = !open;
          setLocalOpen(next);
          if (node.bind) {
            const key = node.bind;
            onUpdateState((prev) => ({ ...prev, [key]: next }));
          }
        }}
        className="flex w-full cursor-pointer items-center justify-between gap-md border-0 bg-transparent p-0 py-xs text-left"
      >
        <span className="flex min-w-0 flex-col gap-xxs">
          <span className="text-sm font-medium text-primary">
            {interpolateTemplate(node.title, state)}
          </span>
          {node.subtitle ? (
            <span className="text-xs text-tertiary">
              {interpolateTemplate(node.subtitle, state)}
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
        <Children {...props} nodes={node.body} />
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
