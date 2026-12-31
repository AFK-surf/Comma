import { messages as liveMessages } from "@comma/i18n";
import { useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import { PlusSmallIcon, SparklesIcon } from "@comma/ui/components/icons";
import { toast } from "@comma/ui/components/toast";
import { isReducedMotionEnabled } from "@comma/ui/tokens";
import {
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type ReactNode,
} from "react";
import { createPortal, flushSync } from "react-dom";
import {
  SpaceChrome,
  SpaceChromeProvider,
  type SpaceChromeLook,
} from "../../shell/SpaceChrome";
import { paintSpaceChrome, SpaceGrain } from "../theme/SpaceThemeGround";
import { deriveSpaceChromeTokens } from "../theme/spaceThemeMath";
import { spaceThemeName } from "../theme/SpaceThemePicker";
import { SpaceThemePopover } from "../theme/SpaceThemePopover";
import { HomeSpaceBar } from "./HomeSpaceBar";
import {
  HomeSpaceMenu,
  type HomeMenuState,
  type HomeSpaceMenuActions,
} from "./HomeSpaceMenu";
import {
  CreateSpaceForm,
  HomeSpacePane,
  SpaceIconPickerPopover,
} from "./HomeSpacePanes";
import {
  HomeWidgetFace,
  HomeWidgetGrid,
  type HomeWidgetGridHost,
  type HomeWidgetView,
} from "./HomeWidgetGrid";
import { useHoldWebIntro } from "../../web-intro/holdWebIntro";
import { subscribeHomeCommand, type HomeCommand } from "./homeCommands";
import { useHomeLayout, type HomeLayoutAdapter } from "./homeLayoutAdapter";
import {
  homeDefaultSpace,
  homeSpaceIsFull,
  homeSpaceLimit,
  homeSpaceNameLimit,
  isMaking,
  newSpaceId,
  readyHomeWidgets,
  resolveHomeWidgets,
  type HomeLoopSource,
  type HomeSpaceRecord,
  type HomeWidgetRecord,
} from "./homeLayoutModel";
import { homeEasing, homeMoves } from "./homeMotion";

import { PaneTravel } from "./paneTravel";
import { freeSpaceIcon } from "./spaceIcons";
import { SpaceTravel, travelGap, type TravelPage } from "./spaceTravel";
import { useShownSpaceTheme, useSpaceGroundLayer } from "./spaceWorn";
import { themeOf, useSpaceLook, useSystemAppearance } from "./useSpaceTheme";
import { WidgetDrag } from "./widgetDrag";
import { WidgetResize } from "./widgetResize";
import {
  insertWidget,
  resizeWidget,
  restoreWidget,
  widgetPlaces,
  widgetRows,
  type HomeWidgetSize,
  type WidgetRow,
} from "./widgetGrid";
import type { WidgetGridMotion } from "./widgetGridMotion";
import { askedView } from "./WidgetBeingMade";
import { readWidgetDraft, writeWidgetDraft } from "./widgetDraft";
import { useWidgetDock, useWidgetFocus, writeWidgetFocus } from "./widgetFocus";
import type { WidgetPosterPayload } from "../../chat/share-image/renderWidgetPosterCanvas";
import { WidgetShareImageDialog } from "../../chat/share-image/WidgetShareImageDialog";
import { WidgetSpotlight } from "./WidgetSpotlight";
import { askWidgetAgain, type SendToComma } from "./widgetRequest";

/** Before the left side was measured: its width at the default size of the rail. */
const usualWidth = 320;
const rowHeight = 28;
/** Padding and title of a card: what of its height is not rows. */
const cardChrome = 52;
const cardExit = 100;
const swipeSlack = 8;
/** A card that came in is there: the next draw does not bring it in again. */
const arrival = 400;

type Pane = "create" | "decide";
const draftSpaceId = "draft";
const newDraft: HomeSpaceRecord = { id: draftSpaceId, name: "", isDefault: false };
/** A Space half made stays made as far as it was, also over a visit elsewhere. */
const spaceDrafts = new Map<string, HomeSpaceRecord>();

export interface HomeDecide {
  /** "5 to decide". */
  label: string;
  title: string;
  open: boolean;
  /** In-flow controls aligned to the end of the pane header. */
  trailing?: ReactNode;
  /** Its cards shown here; absent, `onOpen` shows them elsewhere. */
  view: ReactNode;
  /** Absent with nothing to decide. */
  onOpen: (() => void) | undefined;
  onClose: () => void;
}

export interface HomeSpacesProps {
  /** Home is on screen: its keys are its own. */
  active: boolean;
  date: string;
  decide: HomeDecide;
  draftKey: string;
  greeting: string;
  layout: HomeLayoutAdapter;
  loops: readonly HomeLoopSource[];
  /** Sends a sentence to Comma as it reads. */
  onAsk?: SendToComma | undefined;
  /** What runs now: above the widgets of every Space, not one of them. */
  strip: ReactNode;
  /** Builds a visual poster payload for Share as Image on a ready widget. */
  sharePayloadOf?:
    | ((
        widget: HomeWidgetRecord,
        space: HomeSpaceRecord | undefined
      ) => WidgetPosterPayload | undefined)
    | undefined;
  viewOf: (widget: HomeWidgetRecord) => HomeWidgetView | undefined;
}

/**
 * Home's left side. The date, what waits on the reader and the running Tasks
 * stand still; a Space's name and its widgets turn as pages below and above
 * them, and the bar adds and switches. The window's chrome, and all of this with
 * it, wears the Space's own look (spaceWorn.tsx).
 */
export function HomeSpaces({
  active,
  date,
  decide,
  draftKey,
  greeting,
  layout,
  loops,
  onAsk,
  sharePayloadOf,
  strip,
  viewOf,
}: HomeSpacesProps) {
  const messages = useCommaMessages();
  const lookOf = useSpaceLook();
  const systemAppearance = useSystemAppearance();
  const layer = useSpaceGroundLayer();
  const state = useHomeLayout(layout);
  const resolved = useMemo(() => resolveHomeWidgets(state, loops), [loops, state]);
  const askAgain = useCallback(
    (widget: HomeWidgetRecord) => {
      if (onAsk) askWidgetAgain(layout, widget.id, widget.asked!, onAsk);
    },
    [layout, onAsk]
  );
  const dropAsked = useCallback(
    (widget: HomeWidgetRecord) =>
      layout.dispatch({ type: "widget.remove", id: widget.id, at: uiClock.now() }),
    [layout]
  );
  useEffect(
    () =>
      layout.onRefused(() =>
        toast.error(() => liveMessages.home_layout_not_saved(), { id: "home-layout" })
      ),
    [layout]
  );
  // Each widget with something to show, and what it shows.
  const { shown, views } = useMemo(() => {
    const seen = new Map<string, HomeWidgetView>();
    const faceOf = (widget: HomeWidgetRecord) =>
      isMaking(widget)
        ? askedView(
            widget,
            {
              icon: <SparklesIcon />,
              onCancel: () => dropAsked(widget),
              onRetry: () => askAgain(widget),
            },
            messages
          )
        : viewOf(widget);
    const bySpace = new Map<string, readonly HomeWidgetRecord[]>();
    for (const [id, widgets] of resolved)
      bySpace.set(
        id,
        widgets.filter((widget) => {
          const face = faceOf(widget);
          if (face) seen.set(widget.id, face);
          return face !== undefined;
        })
      );
    return { shown: bySpace, views: seen };
  }, [askAgain, dropAsked, messages, resolved, viewOf]);

  const stage = useRef<HTMLDivElement>(null);
  const pages = useRef<HTMLDivElement>(null);
  /** The page shown, in its Space's own look. */
  const ground = useRef<HTMLDivElement>(null);
  const dots = useRef<HTMLDivElement>(null);
  const column = useRef<HTMLDivElement>(null);
  const grids = useRef(new Map<string, WidgetGridMotion>());
  const drag = useRef<WidgetDrag | undefined>(undefined);
  const pull = useRef<WidgetResize | undefined>(undefined);
  const inHand = useCallback(
    () => (drag.current?.carrying ?? pull.current?.carrying) !== undefined,
    []
  );
  const latest = useRef({ layout, shown, state, messages });
  useLayoutEffect(() => {
    latest.current = { layout, shown, state, messages };
  });

  const [travel] = useState(
    () =>
      new SpaceTravel(state.activeSpaceId, {
        order: () => latest.current.state.spaces.map((space) => space.id),
        width: () => pages.current?.clientWidth ?? usualWidth,
        arrive: (id) => latest.current.layout.dispatch({ type: "space.activate", id }),
      })
  );
  useEffect(() => () => travel.dispose(), [travel]);
  const view = useSyncExternalStore(travel.subscribe, travel.snapshot, travel.snapshot);
  useLayoutEffect(() => travel.go(state.activeSpaceId), [state.activeSpaceId, travel]);

  const spaceOf = (id: string) => state.spaces.find((space) => space.id === id);
  const here = spaceOf(view.nearest) ?? homeDefaultSpace(state);

  const [heldId, setHeldId] = useState<string>();
  const [sizing, setSizing] = useState<{ id: string; size: HomeWidgetSize }>();
  const [arrived, setArrived] = useState<string>();
  useEffect(
    () => (arrived ? uiClock.after(arrival, () => setArrived(undefined)) : undefined),
    [arrived]
  );
  // One just asked for comes in from wherever it was asked: here, or a composer.
  const [ready, setReady] = useState("");
  const [known, setKnown] = useState(state.widgets);
  if (known !== state.widgets) {
    setKnown(state.widgets);
    const asked = state.widgets.find(
      (widget) => isMaking(widget) && !known.some(({ id }) => id === widget.id)
    );
    if (asked) setArrived(asked.id);
    const made = state.widgets.find(
      (widget) =>
        widget.ui && known.some((before) => before.id === widget.id && isMaking(before))
    );
    if (made) setReady(messages.home_widget_is_ready({ title: made.title ?? "" }));
  }
  /** What the composer beside this writes about; the widget is drawn there too. */
  const focus = useWidgetFocus(draftKey);
  const dock = useWidgetDock(draftKey);
  // Live canvas dim/highlight reads `repliedId` directly from `focus`.
  const repliedId = focus?.kind === "reply" ? focus.widget.id : undefined;
  // Keep the dock portal populated while `ComposerModeSlot` runs its 240ms exit fold
  // (`focus === undefined` while `dock` is still mounted), clearing once `dock` unmounts.
  const [lastDockFocus, setLastDockFocus] = useState(focus);
  if (focus !== undefined && lastDockFocus !== focus) {
    setLastDockFocus(focus);
  } else if (focus === undefined && !dock && lastDockFocus !== undefined) {
    setLastDockFocus(undefined);
  }
  const dockedFocus = focus ?? (dock ? lastDockFocus : undefined);
  const dockedReplyId =
    dockedFocus?.kind === "reply" ? dockedFocus.widget.id : undefined;
  // A Loop may end while it is written about: it stays in sight as it last was.
  const [lastReplied, setLastReplied] = useState<{
    id: string;
    view: HomeWidgetView;
    size: HomeWidgetSize;
  }>();
  const nowReplied = dockedReplyId === undefined ? undefined : views.get(dockedReplyId);
  const nowRepliedSize =
    dockedReplyId === undefined
      ? undefined
      : state.widgets.find((widget) => widget.id === dockedReplyId)?.size;
  if (
    dockedReplyId !== undefined &&
    nowReplied &&
    (lastReplied?.id !== dockedReplyId ||
      lastReplied?.view !== nowReplied ||
      lastReplied?.size !== (nowRepliedSize ?? "large"))
  ) {
    setLastReplied({
      id: dockedReplyId,
      view: nowReplied,
      size: nowRepliedSize ?? "large",
    });
  } else if (dockedReplyId === undefined && !dock && lastReplied !== undefined) {
    setLastReplied(undefined);
  }
  const replied =
    nowReplied ?? (lastReplied?.id === dockedReplyId ? lastReplied?.view : undefined);
  /** As it stands on Home, so it reads as the same card. */
  const repliedSize =
    nowRepliedSize ??
    (lastReplied?.id === dockedReplyId ? lastReplied?.size : undefined) ??
    "large";
  const [editing, setEditing] = useState(false);
  const [renaming, setRenaming] = useState<string>();
  const [sharePoster, setSharePoster] = useState<WidgetPosterPayload | null>(null);
  const [shareOpen, setShareOpen] = useState(false);
  const [menu, setMenu] = useState<HomeMenuState & { at?: Point; turn?: number }>();
  const [menuOpen, setMenuOpen] = useState(false);
  const menuTurn = useRef(0);
  const lastSpotlightWidgetId = useRef<string | undefined>(undefined);
  if (menu?.target.kind === "widget") {
    lastSpotlightWidgetId.current = menu.target.widget.id;
  }

  // The pane open over the pages, and the one still on its way out.
  const [ownPane, setPane] = useState<Exclude<Pane, "decide">>();
  // One that makes something waits, as it was left, while there is nowhere to keep it.
  const pane: Pane | undefined = decide.open
    ? "decide"
    : layout.ready
      ? ownPane
      : undefined;
  const [shownPane, setShownPane] = useState<Pane>();
  if (pane && pane !== shownPane) setShownPane(pane);
  const [depth] = useState(() => new PaneTravel(() => setShownPane(undefined)));
  useLayoutEffect(() => {
    depth.attachStage(stage.current);
    return () => depth.dispose();
  }, [depth]);
  useLayoutEffect(() => depth.go(pane !== undefined), [depth, pane]);
  const closePane = () => {
    if (decide.open) decide.onClose();
    setPane(undefined);
  };
  const openCreate = () => {
    if (state.spaces.length >= homeSpaceLimit) {
      toast.error(messages.home_space_limit(), { id: "home-layout" });
      return;
    }
    if (decide.open) decide.onClose();
    setEditing(false);
    if (!draft.icon) setDraft({ ...draft, icon: freeSpaceIcon(state.spaces) });
    setPane("create");
  };
  const newWidget = onAsk
    ? () => {
        closePane();
        setEditing(false);
        // It goes to the Space it is asked for in, wherever the last one was to go.
        if (focus?.kind !== "new") writeWidgetDraft(draftKey, { spaceId: undefined });
        writeWidgetFocus(draftKey, { kind: "new" });
      }
    : undefined;

  const [draft, setDraft] = useState<HomeSpaceRecord>(
    () => spaceDrafts.get(draftKey) ?? newDraft
  );
  const changeDraft = (next: HomeSpaceRecord) => {
    setDraft(next);
    if (next === newDraft) spaceDrafts.delete(draftKey);
    else spaceDrafts.set(draftKey, next);
  };
  const creating = pane === "create";
  // The chrome takes the look of the Space being made.
  useShownSpaceTheme(active, themeOf(creating ? draft : here));

  // The left side itself: the theme picker opens beside it.
  const [side, setSide] = useState<HTMLElement | null>(null);
  const [theming, setTheming] = useState<{ id: string; at: Point }>();
  const [themeOpen, setThemeOpen] = useState(false);
  const [iconPicking, setIconPicking] = useState<{
    id: string;
    trigger: { current: HTMLElement | null };
  }>();
  const [iconPickerOpen, setIconPickerOpen] = useState(false);
  const openTheme = (id: string, at: Point) => {
    setIconPickerOpen(false);
    setRenaming(undefined);
    setTheming({ id, at });
    setThemeOpen(true);
  };
  const openIconPicker = (space: HomeSpaceRecord) => {
    setThemeOpen(false);
    setRenaming(undefined);
    const triggerNode =
      dots.current?.querySelector<HTMLElement>(
        `[data-space-id="${CSS.escape(space.id)}"]`
      ) ?? dots.current;
    setIconPicking({ id: space.id, trigger: { current: triggerNode } });
    setIconPickerOpen(true);
  };
  useHoldWebIntro(
    active &&
      (pane !== undefined ||
        editing ||
        renaming !== undefined ||
        themeOpen ||
        iconPickerOpen)
  );
  const themed = theming?.id === draftSpaceId ? draft : spaceOf(theming?.id ?? "");
  const iconPicked = spaceOf(iconPicking?.id ?? "");

  const [width, setWidth] = useState(usualWidth);
  useLayoutEffect(() => {
    const node = column.current!;
    if (node.clientWidth) setWidth(node.clientWidth);
    if (typeof ResizeObserver === "undefined") return undefined;
    const observer = new ResizeObserver(([entry]) => {
      const next = entry!.contentRect.width;
      if (!next) return;
      // The cards follow the edge as it is dragged; React hears of whole rows.
      for (const grid of grids.current.values()) grid.setWidth(next);
      setWidth(next);
    });
    observer.observe(node);
    return () => observer.disconnect();
  }, []);
  const listRows = Math.max(2, Math.floor((width - cardChrome) / rowHeight));

  const arrange = useCallback((spaceId: string, rows: readonly WidgetRow[]) => {
    const now = latest.current;
    now.layout.dispatch({
      type: "widgets.arrange",
      spaceId,
      places: widgetPlaces(rows),
      shown: now.shown.get(spaceId),
    });
  }, []);
  /** Says so where nothing more fits in a Space. */
  const isFull = useCallback((spaceId: string) => {
    const { layout: home, messages: labels } = latest.current;
    const now = home.state();
    if (!homeSpaceIsFull(now, spaceId)) return false;
    const name = now.spaces.find(({ id }) => id === spaceId)?.name;
    toast.error(labels.home_widget_space_full({ space: name || labels.nav_home() }), {
      id: "home-layout",
    });
    return true;
  }, []);
  const send = useCallback(
    (id: string, spaceId: string) => {
      const now = latest.current;
      const from = now.state.activeSpaceId;
      const widget = now.shown.get(from)?.find((item) => item.id === id);
      if (!widget || isFull(spaceId)) return;
      now.layout.dispatch({
        type: "widgets.arrange",
        spaceId,
        places: widgetPlaces(
          insertWidget(widgetRows(now.shown.get(spaceId) ?? []), widget)
        ),
        shown: [...(now.shown.get(from) ?? []), ...(now.shown.get(spaceId) ?? [])],
      });
    },
    [isFull]
  );

  // The cards on their way out, and what takes each off once it is.
  const leaving = useRef(new Map<string, { cancel: () => void; take: () => void }>());
  useEffect(() => {
    const cards = leaving.current;
    return () => {
      // Home goes: nothing is left to fade, and what was taken off is off.
      for (const { cancel, take } of cards.values()) {
        cancel();
        take();
      }
    };
  }, []);
  const remove = useCallback(
    (widget: HomeWidgetRecord) => {
      if (leaving.current.has(widget.id)) return;
      const now = latest.current;
      const { spaceId } = widget;
      const before = now.shown.get(spaceId) ?? [];
      const name = viewOf(widget)?.title ?? "";
      const take = () => {
        leaving.current.delete(widget.id);
        now.layout.dispatch({
          type: "widget.remove",
          id: widget.id,
          at: uiClock.now(),
          shown: before,
        });
        // Nothing was made yet to put back.
        if (isMaking(widget)) return;
        toast(() => messages.home_widget_removed({ title: name }), {
          id: "home-layout",
          actions: [
            {
              label: () => messages.home_review_undo(),
              onPress: () => {
                // Only this one comes back: what was moved or sized since stays so.
                const { shown: standing, state: home } = latest.current;
                const there = home.spaces.some(({ id }) => id === spaceId);
                const to = there ? spaceId : homeDefaultSpace(home).id;
                const others = (standing.get(to) ?? []).filter(
                  ({ id }) => id !== widget.id
                );
                const rows = widgetRows(others);
                now.layout.dispatch({
                  type: "widgets.arrange",
                  spaceId: to,
                  places: widgetPlaces(
                    there
                      ? restoreWidget(rows, widgetRows(before), widget.id)
                      : insertWidget(rows, widget)
                  ),
                  // The store has it no more: it is put back as it was, and theirs to keep.
                  restore: { ...widget, kept: true },
                  shown: [...others, { ...widget, kept: true }],
                });
              },
            },
          ],
        });
      };
      const card = stage.current?.querySelector(
        `[data-widget-id="${CSS.escape(widget.id)}"] > .comma-widget-lift`
      );
      if (!card?.animate || isReducedMotionEnabled()) return take();
      card.animate(
        { opacity: 0, scale: 0.96 },
        { duration: cardExit, fill: "forwards" }
      );
      leaving.current.set(widget.id, { cancel: uiClock.after(cardExit, take), take });
    },
    [messages, viewOf]
  );

  const resize = useCallback(
    (widget: HomeWidgetRecord, size: HomeWidgetSize) =>
      arrange(
        widget.spaceId,
        resizeWidget(
          widgetRows(latest.current.shown.get(widget.spaceId) ?? []),
          widget.id,
          size
        )
      ),
    [arrange]
  );

  const openWidgetMenu = useCallback<HomeWidgetGridHost["menu"]>(
    (widget, card) => {
      if (!layout.ready) return;
      // All of it shows, and the menu under it.
      card.scrollIntoView({ block: "nearest" });
      const face = viewOf(widget);
      setMenu({
        target: {
          kind: "widget",
          widget,
          sized: !face?.oneSize,
          updatedAt: face?.updatedAt,
        },
        trigger: { current: card },
        offsets: null,
        turn: ++menuTurn.current,
      });
      setMenuOpen(true);
    },
    [layout, viewOf]
  );

  // One host for as long as Home stands: what a card may ask for changes with
  // each read, and the cards do not draw again for that.
  const asks = useRef({ menu: openWidgetMenu, remove });
  useLayoutEffect(() => {
    asks.current = { menu: openWidgetMenu, remove };
  });
  const [gridHost] = useState<HomeWidgetGridHost>(() => ({
    register: (spaceId, grid) => {
      grids.current.set(spaceId, grid);
      return () => {
        if (grids.current.get(spaceId) === grid) grids.current.delete(spaceId);
      };
    },
    carrying: inHand,
    arrange,
    resize,
    remove: (widget) => asks.current.remove(widget),
    menu: (...at) => asks.current.menu(...at),
  }));

  // A widget is carried from page to page and onto the bar: one drag for them all.
  useEffect(() => {
    const iconAt = (x: number, y: number) => {
      const bar = dots.current?.getBoundingClientRect();
      if (!bar || y < bar.top || y > bar.bottom) return undefined;
      return [...dots.current!.children].find((icon) => {
        const box = icon.getBoundingClientRect();
        return x >= box.left && x <= box.right;
      }) as HTMLElement | undefined;
    };
    const shared = {
      grid: (id: string) => grids.current.get(id),
      activeSpace: () => latest.current.state.activeSpaceId,
      held: (id: string | undefined) => {
        travel.keep(id === undefined ? undefined : latest.current.state.activeSpaceId);
        setHeldId(id);
      },
    };
    const corner = new WidgetResize(pages.current!, {
      ...shared,
      show: (id, size) => flushSync(() => setSizing(size && { id, size })),
      resize: (id, size) =>
        flushSync(() => {
          const widget = latest.current.state.widgets.find((one) => one.id === id);
          if (widget) resize(widget, size);
          setSizing(undefined);
        }),
    });
    pull.current = corner;
    const mine = new WidgetDrag(pages.current!, {
      ...shared,
      spaceAt: (x, y) => iconAt(x, y)?.dataset.spaceId,
      aimAt: (id) => {
        for (const icon of dots.current?.children ?? [])
          icon.toggleAttribute(
            "data-aimed",
            id !== undefined && (icon as HTMLElement).dataset.spaceId === id
          );
      },
      showSpace: (id) =>
        flushSync(() => latest.current.layout.dispatch({ type: "space.activate", id })),
      settled: () => travel.settled,
      arrange: (spaceId, places) =>
        flushSync(() => arrange(spaceId, widgetRows(places))),
      send: (id, spaceId) => flushSync(() => send(id, spaceId)),
    });
    drag.current = mine;
    return () => {
      mine.dispose();
      drag.current = undefined;
      corner.dispose();
      pull.current = undefined;
    };
  }, [arrange, resize, send, travel]);

  // A sideways wheel or finger turns the page, one to one.
  const several = state.spaces.length > 1;
  useEffect(() => {
    const node = pages.current!;
    if (!several) return undefined;
    const onWheel = (event: WheelEvent) => {
      if (Math.abs(event.deltaX) <= Math.abs(event.deltaY)) return;
      event.preventDefault();
      if (!inHand()) travel.wheel(event.deltaX, uiClock.monotonic());
    };
    let swipe: { id: number; x: number; y: number; on: boolean } | undefined;
    const onDown = (event: PointerEvent) => {
      if (event.pointerType === "touch" && event.isPrimary)
        swipe = { id: event.pointerId, x: event.clientX, y: event.clientY, on: false };
    };
    const onMove = (event: PointerEvent) => {
      if (!swipe || event.pointerId !== swipe.id) return;
      if (inHand()) return void (swipe = undefined);
      const by = swipe.x - event.clientX;
      if (!swipe.on) {
        if (Math.abs(event.clientY - swipe.y) > swipeSlack) swipe = undefined;
        else if (Math.abs(by) > swipeSlack)
          swipe = { ...swipe, x: event.clientX, on: true };
        return;
      }
      swipe.x = event.clientX;
      travel.pullBy(by, uiClock.monotonic());
    };
    const onUp = (event: PointerEvent) => {
      if (!swipe || event.pointerId !== swipe.id) return;
      if (swipe.on) travel.release();
      swipe = undefined;
    };
    node.addEventListener("wheel", onWheel, { passive: false });
    node.addEventListener("pointerdown", onDown);
    node.addEventListener("pointermove", onMove);
    node.addEventListener("pointerup", onUp);
    node.addEventListener("pointercancel", onUp);
    return () => {
      node.removeEventListener("wheel", onWheel);
      node.removeEventListener("pointerdown", onDown);
      node.removeEventListener("pointermove", onMove);
      node.removeEventListener("pointerup", onUp);
      node.removeEventListener("pointercancel", onUp);
    };
  }, [inHand, several, travel]);

  // What runs grew or shrank by a row: the pages are there, and drawn on the way.
  const makeWay = useCallback((by: number) => {
    const node = pages.current;
    if (!node?.animate || isReducedMotionEnabled()) return;
    const from = by + new DOMMatrixReadOnly(getComputedStyle(node).transform).m42;
    for (const running of node.getAnimations()) running.cancel();
    node.animate([{ transform: `translateY(${from}px)` }, { transform: "none" }], {
      duration: homeMoves,
      easing: homeEasing,
    });
  }, []);

  const goTo = (id: string) => {
    closePane();
    setIconPickerOpen(false);
    layout.dispatch({ type: "space.activate", id });
  };
  const ending = editing && pane === undefined;
  useEffect(() => {
    if (!active || !ending) return undefined;
    const onKey = (event: globalThis.KeyboardEvent) => {
      // Esc puts a card in hand down first, and closes a menu first.
      if (event.key !== "Escape" || event.defaultPrevented) return;
      if (inHand() || menuOpen || themeOpen || iconPickerOpen) return;
      setEditing(false);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [active, ending, iconPickerOpen, inHand, menuOpen, themeOpen]);
  useEffect(() => {
    // Under a pane the pages stay as they are.
    if (!active || !several || pane !== undefined) return undefined;
    const onKey = (event: globalThis.KeyboardEvent) => {
      const way = event.key === "ArrowRight" ? 1 : event.key === "ArrowLeft" ? -1 : 0;
      if (!way || !event.altKey || event.shiftKey || event.metaKey === event.ctrlKey)
        return;
      const { spaces, activeSpaceId } = latest.current.state;
      const next =
        spaces[spaces.findIndex((space) => space.id === activeSpaceId) + way];
      event.preventDefault();
      if (next) latest.current.layout.dispatch({ type: "space.activate", id: next.id });
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [active, pane, several]);

  const deleteSpace = (space: HomeSpaceRecord) => {
    const index = state.spaces.findIndex(({ id }) => id === space.id);
    // Those with nothing to say now too: they come back with the others.
    const places = widgetPlaces(
      widgetRows(
        state.widgets.filter(
          ({ removedAt, spaceId }) => spaceId === space.id && removedAt === undefined
        )
      )
    );
    layout.dispatch({ type: "space.delete", id: space.id });
    toast(() => messages.home_space_deleted({ space: space.name }), {
      id: "home-layout",
      actions: [
        {
          label: () => messages.home_review_undo(),
          onPress: () =>
            layout.dispatch({ type: "space.restore", space, index, places }),
        },
      ],
    });
  };
  const editedId = editing ? state.activeSpaceId : undefined;
  const actions: HomeSpaceMenuActions = {
    edit: (space) => {
      goTo(space.id);
      setEditing(editedId !== space.id);
    },
    theme: (space) => {
      goTo(space.id);
      openTheme(space.id, menu?.at ?? middleOf(dots.current!));
    },
    changeIcon: (space) => {
      goTo(space.id);
      openIconPicker(space);
    },
    rename: (space) => {
      goTo(space.id);
      setThemeOpen(false);
      setIconPickerOpen(false);
      setRenaming(space.id);
    },
    deleteSpace,
    resize,
    send: (widget, spaceId) => send(widget.id, spaceId),
    remove,
    share:
      sharePayloadOf &&
      ((widget) => {
        const space = spaceOf(widget.spaceId);
        const payload = sharePayloadOf(widget, space);
        if (!payload) return;
        setSharePoster({
          ...payload,
          theme: payload.theme ?? themeOf(space),
          systemAppearance: payload.systemAppearance ?? systemAppearance,
          spaceName:
            payload.spaceName ?? (space && !space.isDefault ? space.name : undefined),
        });
        setShareOpen(true);
      }),
    reply:
      onAsk &&
      ((widget) => {
        setEditing(false);
        writeWidgetFocus(draftKey, {
          kind: "reply",
          title: views.get(widget.id)?.title ?? "",
          widget,
        });
      }),
    refresh:
      layout.refreshWidget &&
      (async (widget) => {
        if (layout.refreshingIds?.().has(widget.id)) return;
        try {
          await layout.refreshWidget?.(widget.id);
        } catch {
          toast.error(messages.chat_failed(), { id: "home-widget-refresh" });
        }
      }),
  };

  const command = useRef<(command: HomeCommand) => void>(undefined);
  useLayoutEffect(() => {
    command.current = (asked) => {
      if (asked === "new-space") openCreate();
      else if (asked === "new-widget") newWidget?.();
      else {
        closePane();
        if (asked === "edit-layout") setEditing(true);
        else openTheme(here.id, middleOf(dots.current!));
      }
    };
  });
  // Until Home can keep what comes of it, a command waits.
  const { ready: isReady } = layout;
  useEffect(
    () =>
      isReady ? subscribeHomeCommand((asked) => command.current!(asked)) : undefined,
    [isReady]
  );

  const openSpaceMenu = (space: HomeSpaceRecord, trigger: HTMLElement, at: Point) => {
    if (!layout.ready) return;
    setMenu({
      at,
      target: { kind: "space", space, bare: !shown.get(space.id)?.length },
      trigger: { current: trigger },
      offsets: null,
      turn: ++menuTurn.current,
    });
    setMenuOpen(true);
  };

  // What Home has that stands nowhere now, with something to show.
  const placedWidgets = [...shown.values()].flat();
  const ws = state.workspaceId ?? "";
  const spare = readyHomeWidgets(placedWidgets, here.id, loops, ws).flatMap(
    (widget) => {
      const seen = viewOf(widget);
      return seen
        ? [{ icon: seen.icon, title: seen.title, widget: { ...widget, kept: true } }]
        : [];
    }
  );
  /** It is there already, so nothing is asked: it goes where a new one would. */
  const add = (widget: HomeWidgetRecord) => {
    const spaceId = spaceOf(readWidgetDraft(draftKey).spaceId ?? "")?.id ?? here.id;
    if (isFull(spaceId)) return;
    writeWidgetFocus(draftKey, undefined);
    setArrived(widget.id);
    layout.dispatch({
      type: "widget.add",
      widget: { ...widget, spaceId },
      shown: shown.get(spaceId),
    });
    layout.dispatch({ type: "space.activate", id: spaceId });
  };

  // The sentence turns into the widget it asks for, where it stands.
  const create = () => {
    const id = newSpaceId();
    // It comes in over the form it was made in, not from the Space beside it.
    travel.put(id);
    depth.land();
    layout.dispatch({
      type: "space.create",
      id,
      name: draft.name,
      icon: draft.icon,
      theme: draft.theme,
    });
    changeDraft(newDraft);
    setPane(undefined);
  };

  // An open menu is about what stands there now: a page may come meanwhile.
  // Closing, it says what it was opened with, and not what was just chosen.
  const menuNow = (): HomeMenuState | undefined => {
    if (menu?.target.kind === "space") {
      const space = spaceOf(menu.target.space.id);
      return space ? { ...menu, target: { ...menu.target, space } } : menu;
    }
    const id = menu?.target.widget.id;
    const widget = [...shown.values()].flat().find((one) => one.id === id);
    const face = views.get(id ?? "");
    if (!menu || !widget || !face) return menu;
    return {
      ...menu,
      target: {
        kind: "widget",
        widget,
        sized: !face.oneSize,
        updatedAt: face.updatedAt,
      },
    };
  };
  const shownMenu = menuOpen ? menuNow() : menu;

  const pageOf = (page: TravelPage) => ({
    page,
    space: spaceOf(page.id),
    hidden: page.id !== view.nearest,
  });
  const drawn = view.pages.map(pageOf);
  const nameOf = (space: HomeSpaceRecord | undefined) =>
    space?.name || (space?.isDefault ? greeting : "");
  const activeSpace = spaceOf(state.activeSpaceId) ?? here;

  return (
    <div className="comma-spaces" data-testid="fp-greeting-column" ref={setSide}>
      {layer && drawn.length > 1
        ? createPortal(
            drawn.map(({ page, space }) => (
              <Ground
                key={page.id}
                look={lookOf(themeOf(space))}
                page={page}
                travel={travel}
              />
            )),
            layer
          )
        : null}
      {/* oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- a right click on the empty part opens the menu its icon in the bar opens too. */}
      <div
        className="comma-space-stage"
        inert={pane !== undefined}
        onContextMenu={(event) => {
          if (event.defaultPrevented) return;
          event.preventDefault();
          openSpaceMenu(here, event.currentTarget, {
            x: event.clientX,
            y: event.clientY,
          });
        }}
        ref={stage}
      >
        <header className="comma-space-head">
          <p className="comma-space-date" data-testid="fp-greeting-date">
            {date}
          </p>
          <div className="comma-space-titles">
            {renaming === activeSpace.id ? (
              <RenameSpace
                key={activeSpace.id}
                onDone={(name) => {
                  setRenaming(undefined);
                  if (name !== undefined)
                    layout.dispatch({
                      type: "space.update",
                      id: activeSpace.id,
                      name,
                    });
                }}
                placeholder={activeSpace.isDefault ? greeting : activeSpace.name}
                value={activeSpace.name}
              />
            ) : (
              <h1 className="comma-space-title" data-testid="fp-greeting-title">
                {nameOf(activeSpace)}
              </h1>
            )}
          </div>
          <div className="comma-space-status">
            <button
              aria-expanded={decide.open}
              className="comma-space-decide"
              data-testid="fp-greeting-subtitle"
              disabled={!decide.onOpen}
              onClick={decide.onOpen}
              type="button"
            >
              {decide.label}
            </button>
          </div>
        </header>
        <div aria-hidden className="comma-space-column" ref={column} />
        <Strip held={heldId !== undefined} onResize={makeWay}>
          {strip}
        </Strip>
        <div className="comma-space-pages" ref={pages}>
          {drawn.map(({ hidden, page, space }) => (
            <Travelling
              className="comma-space-page"
              hidden={hidden}
              key={page.id}
              page={page}
              travel={travel}
            >
              <SpaceChromeProvider value={lookOf(themeOf(space))}>
                <SpaceChrome
                  className="comma-space-scope"
                  ref={hidden ? undefined : ground}
                >
                  <HomeWidgetGrid
                    arrived={arrived}
                    editing={editing && page.id === state.activeSpaceId}
                    heldId={heldId}
                    host={gridHost}
                    listRows={listRows}
                    sizing={sizing}
                    menuOpenId={
                      menuOpen && shownMenu?.target.kind === "widget"
                        ? shownMenu.target.widget.id
                        : undefined
                    }
                    newWidgetDisabled={!layout.ready}
                    onNewWidget={newWidget}
                    refreshingIds={layout.refreshingIds?.()}
                    repliedId={repliedId}
                    spaceId={page.id}
                    views={views}
                    widgets={shown.get(page.id) ?? noWidgets}
                    width={width}
                  />
                </SpaceChrome>
              </SpaceChromeProvider>
            </Travelling>
          ))}
        </div>
      </div>
      <output className="sr-only">{ready}</output>
      {shownPane === "create" ? (
        <HomeSpacePane
          label={messages.home_space_create_title()}
          leaving={!pane}
          onClose={() => {
            changeDraft(newDraft);
            closePane();
          }}
          testId="home-pane-create"
          travel={depth}
        >
          <CreateSpaceForm
            draft={draft}
            onCancel={() => {
              changeDraft(newDraft);
              closePane();
            }}
            onChange={(change) => changeDraft({ ...draft, ...change })}
            onCreate={create}
            onTheme={(trigger) => openTheme(draftSpaceId, middleOf(trigger))}
            themeName={spaceThemeName(messages, themeOf(draft))}
          />
        </HomeSpacePane>
      ) : shownPane === "decide" ? (
        <HomeSpacePane
          label={decide.title}
          leaving={!pane}
          onClose={closePane}
          testId="home-pane-decide"
          title={decide.title}
          trailing={decide.trailing}
          travel={depth}
        >
          {decide.view}
        </HomeSpacePane>
      ) : null}
      <HomeSpaceBar
        dotsRef={dots}
        draft={creating ? draft : undefined}
        editing={ending}
        locked={!layout.ready}
        nearest={here.id}
        onDone={() => setEditing(false)}
        onClose={() => {
          if (creating) changeDraft(newDraft);
          closePane();
        }}
        onMenu={(id, trigger, at) => openSpaceMenu(spaceOf(id)!, trigger, at)}
        onMove={(id, index) => layout.dispatch({ type: "space.move", id, index })}
        onNewSpace={openCreate}
        onNewWidget={newWidget}
        onSelect={goTo}
        open={pane !== undefined}
        spaces={state.spaces}
        travel={travel}
      />
      {shownMenu ? (
        <HomeSpaceMenu
          actions={actions}
          editing={editedId}
          isOpen={menuOpen}
          key={
            shownMenu.target.kind === "widget"
              ? `widget:${shownMenu.target.widget.id}:${menu?.turn ?? 0}`
              : `space:${shownMenu.target.space.id}:${menu?.turn ?? 0}`
          }
          onOpenChange={setMenuOpen}
          refreshingWidgetIds={layout.refreshingIds?.()}
          spaces={state.spaces}
          state={shownMenu}
        />
      ) : null}
      {lastSpotlightWidgetId.current ? (
        <WidgetSpotlight
          id={
            menu?.target.kind === "widget"
              ? menu.target.widget.id
              : lastSpotlightWidgetId.current
          }
          key={
            menu?.target.kind === "widget"
              ? menu.target.widget.id
              : lastSpotlightWidgetId.current
          }
          open={menuOpen && menu?.target.kind === "widget"}
        />
      ) : null}
      {dock && replied
        ? createPortal(
            <SpaceChromeProvider value={dockLook}>
              <HomeWidgetFace size={repliedSize} view={replied} />
            </SpaceChromeProvider>,
            dock
          )
        : null}
      {dock && dockedFocus?.kind === "new" && spare.length > 0
        ? createPortal(
            <ul
              aria-label={messages.home_widget_ready()}
              className="comma-widget-ready"
            >
              {spare.map(({ icon, title, widget }) => (
                <li key={widget.id}>
                  <button
                    data-testid="home-widget-ready"
                    onClick={() => add(widget)}
                    type="button"
                  >
                    <span aria-hidden className="comma-widget-icon">
                      {icon}
                    </span>
                    <span>{title}</span>
                    <PlusSmallIcon aria-hidden />
                  </button>
                </li>
              ))}
            </ul>,
            dock
          )
        : null}
      {iconPicking && iconPicked ? (
        <SpaceIconPickerPopover
          icon={iconPicked.icon || (iconPicked.isDefault ? "home" : undefined)}
          isOpen={iconPickerOpen}
          onChange={(icon) =>
            layout.dispatch({ type: "space.update", id: iconPicking.id, icon })
          }
          onOpenChange={setIconPickerOpen}
          placement="top"
          triggerRef={iconPicking.trigger}
        />
      ) : null}
      <WidgetShareImageDialog
        isOpen={shareOpen}
        onClose={() => setShareOpen(false)}
        poster={sharePoster}
      />
      {theming ? (
        <SpaceThemePopover
          anchor={themeOpen && themed ? theming.at : null}
          onChange={(theme) => {
            if (theming.id === draftSpaceId) changeDraft({ ...draft, theme });
            else layout.dispatch({ type: "space.update", id: theming.id, theme });
          }}
          onClose={() => setThemeOpen(false)}
          onPreview={(theme) => {
            const tokens = deriveSpaceChromeTokens(theme, systemAppearance);
            const frame = side?.closest("main");
            if (frame) paintSpaceChrome(frame, tokens);
            // The page is in its own Space's; under the form it stays in it.
            if (theming.id === here.id && ground.current)
              paintSpaceChrome(ground.current, tokens);
          }}
          sidebar={side}
          systemAppearance={systemAppearance}
          value={themeOf(themed)}
        />
      ) : null}
    </div>
  );
}

const noWidgets: readonly HomeWidgetRecord[] = [];
/** Over the composer a widget stands on the page's own ground, in no Space's color. */
const dockLook: SpaceChromeLook = { mode: "auto" };

interface Point {
  readonly x: number;
  readonly y: number;
}
/** Where a control pressed asks for something: its middle. */
const middleOf = (node: Element): Point => {
  const box = node.getBoundingClientRect();
  return { x: box.left + box.width / 2, y: box.top + box.height / 2 };
};

/** What runs now. While a card is in hand it waits: nothing moves under the hand. */
const Strip = memo(
  function Strip({
    children,
    onResize,
  }: {
    children: ReactNode;
    held: boolean;
    onResize: (by: number) => void;
  }) {
    const node = useRef<HTMLDivElement>(null);
    useEffect(() => {
      if (typeof ResizeObserver === "undefined") return undefined;
      let last: number | undefined;
      // Told of a new height before it is drawn.
      const observer = new ResizeObserver(([entry]) => {
        const next = entry!.contentRect.height;
        if (last !== undefined && next !== last) onResize(last - next);
        last = next;
      });
      observer.observe(node.current!);
      return () => observer.disconnect();
    }, [onResize]);
    return (
      <div className="comma-space-strip-slot" ref={node}>
        {children}
      </div>
    );
  },
  (_, next) => next.held
);

/** Moves with the pages: at its own place along the way, less where the reader is. */
function Travelling({
  as: Tag = "div",
  children,
  className,
  hidden,
  page,
  testId,
  travel,
}: {
  as?: "div" | "h1";
  children: ReactNode;
  className: string;
  hidden: boolean;
  page: TravelPage;
  testId?: string | undefined;
  travel: SpaceTravel;
}) {
  const node = useRef<HTMLDivElement & HTMLHeadingElement>(null);
  useLayoutEffect(
    () =>
      travel.follow(({ at }) => {
        const by = page.slot - at;
        node.current!.style.transform = `translate3d(calc(${by * 100}% + ${by * travelGap}px), 0, 0)`;
      }),
    [page, travel]
  );
  return (
    <Tag className={className} data-testid={testId} inert={hidden} ref={node}>
      {children}
    </Tag>
  );
}

/** A Space's ground on its way past. The one further on shows by how far it has come. */
function Ground({
  look,
  page,
  travel,
}: {
  look: SpaceChromeLook;
  page: TravelPage;
  travel: SpaceTravel;
}) {
  const node = useRef<HTMLDivElement>(null);
  useLayoutEffect(
    () =>
      travel.follow(({ at }) => {
        const over = at - (page.slot - 1);
        node.current!.style.opacity = String(Math.max(0, Math.min(1, over)));
      }),
    [page, travel]
  );
  return (
    <SpaceChromeProvider value={look}>
      <SpaceChrome
        className="comma-chrome-ground"
        ref={node}
        style={{ zIndex: page.slot }}
      >
        <SpaceGrain />
      </SpaceChrome>
    </SpaceChromeProvider>
  );
}

function RenameSpace({
  onDone,
  placeholder,
  value,
}: {
  onDone: (name: string | undefined) => void;
  placeholder: string;
  value: string;
}) {
  const messages = useCommaMessages();
  const [name, setName] = useState(value);
  const done = useRef(false);
  const finish = (next: string | undefined) => {
    if (done.current) return;
    done.current = true;
    onDone(next);
  };
  return (
    <input
      aria-label={messages.home_space_name()}
      // oxlint-disable-next-line jsx-a11y/no-autofocus -- the reader asked to rename it.
      autoFocus
      className="comma-space-title comma-space-rename"
      data-testid="home-space-rename"
      maxLength={homeSpaceNameLimit}
      onBlur={() => finish(name)}
      onChange={(event) => setName(event.target.value)}
      onFocus={(event) => event.target.select()}
      onKeyDown={(event) => {
        if (event.key === "Enter" && !event.nativeEvent.isComposing) finish(name);
        else if (event.key === "Escape") {
          event.stopPropagation();
          finish(undefined);
        }
      }}
      placeholder={placeholder}
      value={name}
    />
  );
}
