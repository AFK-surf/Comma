import {
  applyViewAction,
  chartDomain,
  chartTicks,
  checkViewBudget,
  evaluateWhen,
  formatFiniteNumber,
  interpolateTemplate,
  isSafeHttpsUrl,
  monotonePath,
  isSafeSvgShape,
  isTruthyScalar,
  parseViewBox,
  readState,
  resolveNumericValue,
  sanitizeState,
  stepNumber,
  type DeclarativeUiPayload,
  type ViewNode,
  type ViewState,
  type ViewTableCell,
  type ViewTone,
} from "@comma/chat-contract/dynamic-ui-view";
import { useCommaMessages } from "@comma/i18n/react";
import { Badge, type BadgeColor } from "@comma/ui/components/Badge";
import { Button, ButtonGroup } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { Collapse, CollapseContent } from "@comma/ui/components/collapse";
import {
  ArrowUpRightIcon,
  ChevronDownSmallIcon,
  MinusIcon,
  PlusIcon,
} from "@comma/ui/components/icons";
import { Slider } from "@comma/ui/components/slider";
import { Toggle } from "@comma/ui/components/toggle";
import { cx } from "@comma/ui/components/utils";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
} from "react";

type Props = {
  payload: DeclarativeUiPayload;
  savedStateJson?: string | null | undefined;
  locale: string;
  timeZone?: string | undefined;
  onSaveState: (state: ViewState) => void;
  onRequest: (proposal: string) => void;
  onOpenLink: (url: string) => void;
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
  success: "text-success-primary",
  warning: "text-warning-primary",
  error: "text-error-primary",
};

const TONE_BADGE: Record<ViewTone, BadgeColor> = {
  neutral: "gray",
  brand: "brand",
  success: "success",
  warning: "warning",
  error: "error",
};

/**
 * The one warm accent for what matters now (the latest point, an overlap, the
 * sun): vermilion, the error red warmed by the warning orange. Pion:
 * `duv_accent`.
 */
const ACCENT =
  "[--dv-accent:color-mix(in_srgb,var(--color-fg-error-primary)_60%,var(--color-fg-warning-primary))]";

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

/** Whether the metrics drawn here sit three or more to a row (`text-title-2`). */
const DenseMetrics = createContext(false);

/** A 0.5 px rule seen on the card in either theme. */
const RULE =
  "border-[color-mix(in_srgb,var(--color-text-primary)_8%,transparent)] dark:border-[color-mix(in_srgb,var(--color-text-primary)_10%,transparent)]";

/** A range's fill: the ink, bold and plain, or the accent / tone the author names. */
const TONE_FILL: Record<ViewTone, string> = {
  neutral:
    "bg-[color-mix(in_srgb,var(--color-text-primary)_86%,transparent)] dark:bg-[color-mix(in_srgb,var(--color-text-primary)_80%,transparent)]",
  brand: "bg-(--dv-accent)",
  success: "bg-fg-success-primary",
  warning: "bg-fg-warning-primary",
  error: "bg-fg-error-primary",
};

const SVG_INK: Record<string, string> = {
  neutral: ink(86),
  muted: ink(40),
  brand: "var(--dv-accent)",
  success: "var(--color-fg-success-primary)",
  warning: "var(--color-fg-warning-primary)",
  error: "var(--color-fg-error-primary)",
};

/** Series inks: the ink first, then the accent, then the ink fainter. */
const SERIES_INK = ["var(--color-text-primary)", "var(--dv-accent)", ink(40), ink(20)];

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
  locale,
  timeZone,
  onSaveState,
  onRequest,
  onOpenLink,
  onError,
}: Props) {
  const budget = useMemo(() => checkViewBudget(payload.view), [payload.view]);
  const onErrorRef = useRef(onError);
  onErrorRef.current = onError;
  const onSaveRef = useRef(onSaveState);
  onSaveRef.current = onSaveState;

  useEffect(() => {
    if (!budget.ok) onErrorRef.current(budget.reason);
  }, [budget]);

  const [state, setState] = useState<ViewState>(() => {
    const base = sanitizeState(payload.state);
    const restored = parseSavedState(savedStateJson);
    return restored ? { ...base, ...restored } : base;
  });
  const stateRef = useRef(state);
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
        "comma-declarative-ui w-full max-w-[440px] min-w-0 text-sm text-secondary tabular-nums",
        ACCENT
      )}
      data-testid="declarative-ui-view"
    >
      <RenderNode
        node={payload.view}
        state={state}
        locale={locale}
        timeZone={timeZone}
        onUpdateState={updateState}
        onRequest={onRequest}
        onOpenLink={onOpenLink}
      />
    </div>
  );
}

type NodeProps = {
  node: ViewNode;
  state: ViewState;
  locale: string;
  timeZone?: string | undefined;
  onUpdateState: (updater: (prev: ViewState) => ViewState) => void;
  onRequest: (proposal: string) => void;
  onOpenLink: (url: string) => void;
};

function Children(props: NodeProps & { nodes: ViewNode[] }) {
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
  const { node, state, locale, timeZone, onUpdateState, onRequest, onOpenLink } = props;
  if (!evaluateWhen(node.when, state)) return null;
  const text = (template: string) => interpolateTemplate(template, state);

  switch (node.type) {
    case "stack":
      return (
        <div
          className={cx(
            "flex min-w-0 flex-col",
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

    case "grid": {
      const cols = Math.min(4, Math.max(1, node.cols ?? 2));
      return (
        <div
          className={cx("grid min-w-0 gap-x-xl", GAP[node.gap ?? "lg"])}
          style={{ gridTemplateColumns: `repeat(${cols}, minmax(0, 1fr))` }}
        >
          <DenseMetrics.Provider value={cols >= 3}>
            <Children {...props} nodes={node.children} />
          </DenseMetrics.Provider>
        </div>
      );
    }

    case "surface": {
      const observed = formatObservedAt(node.observedAt, locale, timeZone);
      const hasHead = node.title || node.subtitle || node.meta || node.badge;
      return (
        <section
          className="flex min-w-0 flex-col gap-xl rounded-4xl border-[0.5px] border-primary bg-popup-secondary p-2xl shadow-xs dark:inset-shadow-[0_0.5px_0_color-mix(in_srgb,var(--color-text-primary)_6%,transparent)]"
          aria-label={node.title}
        >
          {hasHead ? (
            <header className="flex items-start justify-between gap-md">
              <div className="flex min-w-0 flex-col gap-xxs">
                {node.title ? (
                  <h3 className="m-0 text-title-3 font-semibold tracking-tight text-primary">
                    {text(node.title)}
                  </h3>
                ) : null}
                {node.subtitle ? (
                  <p className="m-0 text-sm text-tertiary">{text(node.subtitle)}</p>
                ) : null}
              </div>
              {node.meta || node.badge ? (
                <div className="flex shrink-0 items-center gap-sm">
                  {node.meta ? (
                    <span className="text-xs text-tertiary">{text(node.meta)}</span>
                  ) : null}
                  {node.badge ? (
                    <Badge color={TONE_BADGE[node.tone ?? "neutral"]} size="sm">
                      {text(node.badge)}
                    </Badge>
                  ) : null}
                </div>
              ) : null}
            </header>
          ) : null}
          <div className="flex min-w-0 flex-col gap-xl">
            <Children {...props} nodes={node.children} />
          </div>
          {node.source || observed ? (
            <footer className="flex flex-wrap items-center justify-between gap-x-md gap-y-xxs text-xs text-quaternary">
              {node.source ? <span>{text(node.source)}</span> : <span />}
              {observed ? <time dateTime={node.observedAt}>{observed}</time> : null}
            </footer>
          ) : null}
        </section>
      );
    }

    case "divider":
      return <hr className={cx("m-0 border-0 border-t-[0.5px]", RULE)} />;

    case "text": {
      const role =
        node.role === "title"
          ? "text-md font-semibold text-primary"
          : node.role === "heading"
            ? "text-sm font-semibold text-primary"
            : node.role === "caption"
              ? "text-xs text-tertiary"
              : node.role === "mono"
                ? "font-mono text-xs text-secondary"
                : "text-sm text-secondary";
      return (
        <p
          className={cx(
            "m-0 whitespace-pre-wrap break-words",
            role,
            node.bold && "font-semibold",
            node.tone && node.tone !== "neutral" && TONE_TEXT[node.tone],
            node.muted && "text-tertiary"
          )}
        >
          {text(node.text)}
        </p>
      );
    }

    case "metric":
      return <DeclarativeMetric node={node} text={text} />;

    case "badge":
      return (
        <Badge
          color={TONE_BADGE[node.tone ?? "neutral"]}
          size="sm"
          className="self-start"
        >
          {text(node.label)}
        </Badge>
      );

    case "progress": {
      const max = typeof node.max === "number" && node.max > 0 ? node.max : 100;
      const val = Math.max(0, Math.min(max, resolveNumericValue(node.value, state)));
      const pct = (val / max) * 100;
      const label = node.label ? text(node.label) : undefined;
      return (
        <div className="flex min-w-0 flex-col gap-sm">
          <div className="flex items-baseline justify-between gap-md text-sm">
            <span className="text-secondary">{label}</span>
            <span className="font-medium text-primary">
              {node.valueText ? text(node.valueText) : `${Math.round(pct)}%`}
            </span>
          </div>
          <div
            aria-hidden
            className="h-1 w-full overflow-hidden rounded-full bg-quaternary"
          >
            <div
              className={cx("h-full rounded-full", TONE_FILL[node.tone ?? "neutral"])}
              style={{ width: `${pct}%` }}
            />
          </div>
        </div>
      );
    }

    case "kv":
      return (
        <dl className="m-0 flex min-w-0 flex-col">
          {node.items.map((item, idx) => (
            <div
              key={idx}
              className={cx(
                "flex items-baseline justify-between gap-lg py-md",
                idx > 0 && cx("border-t-[0.5px]", RULE),
                idx === 0 && "pt-xs",
                idx === node.items.length - 1 && "pb-xs"
              )}
            >
              <dt className="min-w-0 text-sm text-tertiary">{text(item.label)}</dt>
              <dd className="m-0 flex min-w-0 items-center gap-sm text-right">
                <span
                  className={cx(
                    "text-sm font-medium tabular-nums",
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

    case "table":
      return <DeclarativeTable node={node} state={state} />;

    case "chart":
      return <DeclarativeChart node={node} />;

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
                const shapeInk = SVG_INK[shape.tone ?? "neutral"] ?? SVG_INK.neutral;
                const paint = {
                  fill: shape.fill || shape.type === "text" ? shapeInk : "none",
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

    case "button":
      return (
        <Button
          hierarchy="secondary-gray"
          size="medium"
          className={PILL[node.variant ?? "secondary"] ?? PILL.secondary!}
          onPress={() => {
            const outcome = applyViewAction(node.action, state);
            if (outcome.stateChanged) onUpdateState(() => outcome.nextState);
            if (outcome.request) onRequest(outcome.request);
            if (outcome.openUrl) onOpenLink(outcome.openUrl);
          }}
        >
          {text(node.label)}
        </Button>
      );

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

type TextOf = (template: string) => string;

/**
 * A metric with no box of its own: the label quiet, the figure the widget's
 * hero (`text-title-2` three or more to a row), its unit on its baseline, a
 * change as a low-chroma pill.
 */
function DeclarativeMetric({
  node,
  text,
}: {
  node: Extract<ViewNode, { type: "metric" }>;
  text: TextOf;
}) {
  const dense = useContext(DenseMetrics);
  const value =
    typeof node.value === "number" ? formatFiniteNumber(node.value) : text(node.value);
  const delta = node.delta;
  const deltaInk =
    !delta || delta.direction === "flat"
      ? "text-tertiary"
      : (delta.good ?? delta.direction !== "down")
        ? "text-success-primary"
        : "text-error-primary";
  return (
    <div className="flex min-w-0 flex-col gap-xxs">
      <span className="truncate text-sm text-tertiary">{text(node.label)}</span>
      <div className="flex min-w-0 items-baseline gap-xs">
        <span
          className={cx(
            "font-semibold tracking-tight text-primary tabular-nums",
            dense ? "text-title-2" : "text-display-sm"
          )}
        >
          {value}
        </span>
        {node.unit ? (
          <span
            className={cx("font-medium text-tertiary", dense ? "text-sm" : "text-md")}
          >
            {text(node.unit)}
          </span>
        ) : null}
      </div>
      {delta || node.caption ? (
        <span className="flex flex-wrap items-center gap-x-sm gap-y-xxs pt-xxs text-xs text-tertiary">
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
          {node.caption ? <span>{text(node.caption)}</span> : null}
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
  const tickLabels = ticks.map((t) => formatFiniteNumber(t));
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
  const maxSlots = maxDisplayWidth > 12 ? 3 : maxDisplayWidth > 7 ? 4 : 5;
  const stride = Math.max(1, Math.ceil(n / maxSlots));
  const stepPct = isLine
    ? n === 1
      ? 100
      : (stride / (n - 1)) * 100
    : (stride / n) * 100;
  const labelShown = (i: number) =>
    isLine ? (n - 1 - i) % stride === 0 : i % stride === 0;

  return (
    <figure className="m-0 flex min-w-0 flex-col gap-lg">
      {node.title || node.unit ? (
        <figcaption className="flex items-baseline justify-between gap-md text-sm">
          <span className="font-medium text-primary">{node.title}</span>
          {node.unit ? (
            <span className="text-xs text-tertiary">{node.unit}</span>
          ) : null}
        </figcaption>
      ) : null}
      <div className="flex min-w-0 text-micro tabular-nums">
        {/* The values' gutter, sized to the widest rendered tick in the active font. */}
        <div className="relative h-36 max-w-[35%] shrink-0 text-right text-quaternary">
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
                {formatFiniteNumber(t)}
              </span>
            ))}
          </div>
        </div>
        <div className="relative min-w-0 flex-1">
          <div className={cx("relative h-36", isLine && "mr-md")}>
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
                      <stop
                        offset="0"
                        stopColor="var(--color-text-primary)"
                        stopOpacity="0.09"
                      />
                      <stop
                        offset="1"
                        stopColor="var(--color-text-primary)"
                        stopOpacity="0"
                      />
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
                          stroke={SERIES_INK[sIdx % SERIES_INK.length]}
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
                        className="absolute size-[1.125rem] -translate-1/2 rounded-full bg-[color-mix(in_srgb,var(--dv-accent)_18%,transparent)]"
                        style={{ left: `${x(i)}%`, top: `${y(v)}%` }}
                      >
                        <span className="absolute inset-[0.3125rem] rounded-full bg-(--dv-accent) ring-2 ring-[var(--color-bg-popup-secondary)]" />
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
                            title={`${s.name ? `${s.name}, ` : ""}${label}: ${formatFiniteNumber(v)}`}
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
                                  ? "var(--color-text-primary)"
                                  : undefined
                                : SERIES_INK[sIdx % SERIES_INK.length],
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
                  {formatFiniteNumber(first[mark]!)}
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
                style={{ background: SERIES_INK[sIdx % SERIES_INK.length] }}
              />
              {s.name}
            </span>
          ))}
        </div>
      ) : null}
    </figure>
  );
}
