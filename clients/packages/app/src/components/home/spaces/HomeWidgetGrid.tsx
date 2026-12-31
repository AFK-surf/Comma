import { useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import {
  MoreHorizontalIcon,
  PlusIcon,
  ReloadIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { isReducedMotionEnabled, motionWidgetCast } from "@comma/ui/tokens";
import {
  memo,
  useLayoutEffect,
  useMemo,
  useRef,
  useEffect,
  useState,
  type KeyboardEvent,
  type MouseEvent,
  type ReactNode,
} from "react";
import {
  homeSpaceWidgetLimit,
  isMaking,
  type HomeWidgetRecord,
} from "./homeLayoutModel";
import {
  stepWidget,
  widgetRows,
  type HomeWidgetSize,
  type WidgetRow,
  type WidgetStep,
} from "./widgetGrid";
import {
  WidgetComingContext,
  WidgetMakingGrid,
  WidgetSkeleton,
} from "./WidgetBeingMade";
import { WidgetGridMotion } from "./widgetGridMotion";

/** How long what held the page's place takes to go. */
const veilLeaves = { coming: 160, making: 320, lands: motionWidgetCast.duration };

/** Along the widget's corner, about the middle its round is drawn from: a quarter turn with round ends. */
const gripOutline =
  "M24 0A24 24 0 0 1 0 24A4 4 0 0 1 0 16A16 16 0 0 0 16 0A4 4 0 0 1 24 0Z";

/** What a widget shows, and what a press on it opens. */
export interface HomeWidgetView {
  title: string;
  icon?: ReactNode | undefined;
  count?: number | undefined;
  open?: (() => void) | undefined;
  /** When what it shows was last new, where that is known. */
  updatedAt?: number | undefined;
  /** `rows`: how many rows of a list a Large widget has room for. */
  renderBody: (size: HomeWidgetSize, rows: number) => ReactNode;
  /** At this size it has a whole face of its own: no title over it. */
  bare?: HomeWidgetSize | true | undefined;
  /** It has no short form: Large is all it is. */
  oneSize?: boolean | undefined;
  /** Comma is still making it. */
  making?: boolean | undefined;
  testId?: string | undefined;
}

export interface HomeWidgetGridHost {
  register: (spaceId: string, grid: WidgetGridMotion) => () => void;
  /** A widget is in hand: the rows wait until it is down. */
  carrying: () => boolean;
  arrange: (spaceId: string, rows: readonly WidgetRow[]) => void;
  resize: (widget: HomeWidgetRecord, size: HomeWidgetSize) => void;
  remove: (widget: HomeWidgetRecord) => void;
  menu: (widget: HomeWidgetRecord, card: HTMLElement) => void;
}

const steps: Readonly<Record<string, WidgetStep>> = {
  ArrowLeft: "left",
  ArrowRight: "right",
  ArrowUp: "up",
  ArrowDown: "down",
};

/** The widgets of one Space. */
export function HomeWidgetGrid({
  arrived,
  editing,
  heldId,
  host,
  listRows,
  menuOpenId,
  newWidgetDisabled,
  onNewWidget,
  refreshingIds,
  repliedId,
  sizing,
  spaceId,
  views,
  widgets,
  width,
}: {
  /** The widget the reader just added: it comes in, the others are there. */
  arrived: string | undefined;
  editing: boolean;
  heldId: string | undefined;
  host: HomeWidgetGridHost;
  listRows: number;
  /** The widget whose context menu is currently open. */
  menuOpenId?: string | undefined;
  /** Disabled until the layout has loaded its first frame. */
  newWidgetDisabled?: boolean | undefined;
  /** Opens the new-widget composer when the trailing 1x1 card is pressed. */
  onNewWidget?: (() => void) | undefined;
  /** Widget IDs currently refreshing silently in place. */
  refreshingIds?: ReadonlySet<string> | undefined;
  /** The widget the composer writes about now. */
  repliedId: string | undefined;
  /** The widget being pulled to another size, and the one it shows by now. */
  sizing: { id: string; size: HomeWidgetSize } | undefined;
  spaceId: string;
  views: ReadonlyMap<string, HomeWidgetView>;
  widgets: readonly HomeWidgetRecord[];
  width: number;
}) {
  const messages = useCommaMessages();
  const scroller = useRef<HTMLDivElement>(null);
  const node = useRef<HTMLUListElement>(null);
  const slot = useRef<HTMLLIElement>(null);
  const trailing = useRef<HTMLLIElement>(null);
  const [grid] = useState(() => new WidgetGridMotion());
  const initialized = useRef(false);
  const rows = useMemo(() => widgetRows(widgets), [widgets]);
  const byId = new Map(widgets.map((widget) => [widget.id, widget]));
  const hasNewWidget = onNewWidget !== undefined;
  const hideTrailing =
    editing || heldId !== undefined || widgets.length >= homeSpaceWidgetLimit;

  // The cards are attached before this runs: a child's effect is first.
  useLayoutEffect(() => {
    grid.mount(node.current!, scroller.current!);
    const leave = grid.attachSlot(slot.current!);
    return () => {
      leave();
      grid.dispose();
    };
  }, [grid]);
  useLayoutEffect(() => {
    if (!hasNewWidget || !trailing.current) return undefined;
    return grid.attachTrailing(trailing.current);
  }, [grid, hasNewWidget]);
  useLayoutEffect(() => host.register(spaceId, grid), [grid, host, spaceId]);
  useLayoutEffect(() => grid.setWidth(width), [grid, width]);
  useLayoutEffect(() => {
    grid.setTrailingVisible(hasNewWidget && !hideTrailing);
    if (!initialized.current) {
      initialized.current = true;
      grid.place(rows, true);
    } else if (!host.carrying()) {
      grid.place(rows);
    }
  }, [grid, hasNewWidget, hideTrailing, host, rows]);

  return (
    <div className="comma-widget-scroll" data-space-scroll="" ref={scroller}>
      <ul className="comma-widget-grid" data-editing={editing || undefined} ref={node}>
        {rows.flat().map(({ id }) => {
          const widget = byId.get(id)!;
          const view = views.get(id);
          return view ? (
            <HomeWidgetCard
              arrived={arrived === id}
              editing={editing}
              grid={grid}
              host={host}
              key={id}
              listRows={listRows}
              menuOpen={menuOpenId === id}
              refreshing={refreshingIds?.has(id) === true}
              replied={repliedId === id}
              rows={rows}
              shownSize={sizing?.id === id ? sizing.size : widget.size}
              view={view}
              widget={widget}
            />
          ) : null;
        })}
        {onNewWidget ? (
          <li
            aria-hidden={hideTrailing || undefined}
            className="comma-widget-add"
            data-hidden={hideTrailing || undefined}
            inert={hideTrailing || undefined}
            ref={trailing}
          >
            <button
              className="comma-widget-add-button"
              data-no-drag=""
              data-testid="home-widget-new"
              disabled={newWidgetDisabled}
              onClick={onNewWidget}
              tabIndex={hideTrailing ? -1 : undefined}
              type="button"
            >
              <PlusIcon aria-hidden />
              <span>{messages.home_widget_new()}</span>
            </button>
          </li>
        ) : null}
        <li aria-hidden className="comma-widget-slot" ref={slot} />
      </ul>
    </div>
  );
}

/** `children`: its title as something to press, where it opens. */
function WidgetHead({
  children,
  view: { count, icon, title },
}: {
  children?: ReactNode;
  view: HomeWidgetView;
}) {
  return (
    <div className="comma-widget-head">
      {icon ? (
        <span aria-hidden className="comma-widget-icon">
          {icon}
        </span>
      ) : null}
      {children ?? <span className="comma-widget-title">{title}</span>}
      {count ? <span className="comma-widget-count">{count}</span> : null}
    </div>
  );
}

/** What a widget shows, to look at: over the composer that writes about it, or as a chat thumbnail. */
export function HomeWidgetFace({
  className,
  size,
  testId = "home-widget-docked",
  view,
}: {
  className?: string | undefined;
  size: HomeWidgetSize;
  testId?: string | undefined;
  view: HomeWidgetView;
}) {
  return (
    <div
      className={
        className
          ? `comma-chrome comma-space-scope comma-widget comma-widget-docked ${className}`
          : "comma-chrome comma-space-scope comma-widget comma-widget-docked"
      }
      data-size={size}
      data-testid={testId}
      inert
    >
      <div className="comma-widget-body">
        {view.bare === true || view.bare === size ? null : <WidgetHead view={view} />}
        <div className="comma-widget-content">{view.renderBody(size, dockedRows)}</div>
      </div>
    </div>
  );
}
const dockedRows = 4;

const HomeWidgetCard = memo(function HomeWidgetCard({
  arrived,
  editing,
  grid,
  host,
  listRows,
  menuOpen,
  refreshing = false,
  replied,
  rows,
  shownSize: size,
  view,
  widget,
}: {
  arrived: boolean;
  editing: boolean;
  grid: WidgetGridMotion;
  host: HomeWidgetGridHost;
  listRows: number;
  menuOpen: boolean;
  refreshing?: boolean | undefined;
  replied: boolean;
  rows: readonly WidgetRow[];
  shownSize: HomeWidgetSize;
  view: HomeWidgetView;
  widget: HomeWidgetRecord;
}) {
  const messages = useCommaMessages();
  const node = useRef<HTMLLIElement>(null);
  const { id, spaceId } = widget;
  useLayoutEffect(() => grid.attach(id, node.current!), [grid, id]);

  const [coming, setComing] = useState(false);
  const veiled = view.making === true || coming;
  // What holds the page's place, until that has faded: the grid it was made
  // under also over the page being read, and as it lands.
  const [veil, setVeil] = useState<"coming" | "making" | null>(null);
  if (view.making && veil !== "making") setVeil("making");
  else if (coming && !veil) setVeil("coming");
  // One that could not be made has no page to land.
  const lands = veil === "making" && !veiled && !isMaking(widget);
  useEffect(() => {
    if (veiled || !veil) return undefined;
    const leaves = veilLeaves[lands ? "lands" : veil];
    return uiClock.after(isReducedMotionEnabled() ? 0 : leaves, () => setVeil(null));
  }, [lands, veil, veiled]);

  const onKeyDown = (event: KeyboardEvent) => {
    const step = event.altKey && !event.metaKey && !event.ctrlKey && steps[event.key];
    if (!step) return;
    event.preventDefault();
    event.stopPropagation();
    const moved = stepWidget(rows, id, step);
    if (moved !== rows) host.arrange(spaceId, moved);
  };
  const onContextMenu = (event: MouseEvent) => {
    event.preventDefault();
    event.stopPropagation();
    if (editing || host.carrying()) return;
    host.menu(widget, node.current!);
  };

  return (
    // oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- what is in the card has its own roles; ⌥ and an arrow moves the card focus is in, and a right click opens the menu of its ··· button.
    <li
      aria-busy={veiled || refreshing || undefined}
      aria-label={view.title}
      className="comma-widget"
      data-arrived={arrived || undefined}
      data-menu-open={menuOpen ? "true" : undefined}
      data-refreshing={refreshing ? "true" : undefined}
      data-replied={replied || undefined}
      data-size={size}
      data-testid="home-widget"
      data-widget-id={id}
      onContextMenu={onContextMenu}
      onKeyDown={onKeyDown}
      ref={node}
      tabIndex={-1}
    >
      <div className="comma-widget-lift">
        <div aria-hidden className="comma-widget-plate" data-widget-plate="" />
        <div
          className="comma-widget-body"
          data-lands={lands || undefined}
          data-testid={view.testId}
          data-widget-body=""
        >
          {view.bare === true || view.bare === size || view.making ? null : (
            <WidgetHead view={view}>
              {view.open ? (
                <button
                  className="comma-widget-title comma-widget-open"
                  onClick={view.open}
                  type="button"
                >
                  {view.title}
                </button>
              ) : null}
            </WidgetHead>
          )}
          <div
            className="comma-widget-content"
            data-veiled={!veil || lands ? undefined : veiled ? "on" : "off"}
            inert={editing}
          >
            <WidgetComingContext value={setComing}>
              {view.renderBody(size, listRows)}
            </WidgetComingContext>
          </div>
          {veil === "making" ? (
            <WidgetMakingGrid
              id={id}
              lands={lands}
              leaving={!veiled && !lands}
              messages={messages}
              size={size}
            />
          ) : veil ? (
            <WidgetSkeleton leaving={!veiled} />
          ) : null}
        </div>
        {view.oneSize ? null : (
          <button
            aria-label={messages.home_widget_size()}
            className="comma-widget-grip"
            data-no-drag=""
            data-testid="home-widget-grip"
            data-widget-grip=""
            // A pointer pulls it (`widgetResize.ts`); a key has no pointer's count.
            onClick={(event) => {
              if (event.detail === 0)
                host.resize(
                  widget,
                  size === "small" ? "medium" : size === "medium" ? "large" : "small"
                );
            }}
            type="button"
          >
            <svg aria-hidden viewBox="-6 -6 32 32">
              <path d={gripOutline} />
            </svg>
          </button>
        )}
        {editing ? (
          <button
            aria-label={messages.home_widget_remove_named({ title: view.title })}
            className="comma-widget-corner"
            data-no-drag=""
            data-testid="home-widget-remove"
            onClick={() => host.remove(widget)}
            type="button"
          >
            <XIcon />
          </button>
        ) : (
          <>
            {refreshing && !veiled ? (
              <output
                aria-label={messages.home_widget_refresh()}
                className="comma-widget-refreshing"
                data-testid="home-widget-refreshing"
              >
                <ReloadIcon aria-hidden />
              </output>
            ) : null}
            <button
              aria-haspopup="menu"
              aria-label={messages.home_widget_actions({ title: view.title })}
              className="comma-widget-corner comma-widget-more"
              data-no-drag=""
              data-testid="home-widget-actions"
              onClick={() => host.menu(widget, node.current!)}
              type="button"
            >
              <MoreHorizontalIcon />
            </button>
          </>
        )}
      </div>
    </li>
  );
});
