import { shellLayout, isReducedMotionEnabled } from "@comma/ui/tokens";
import {
  createContext,
  useCallback,
  useContext,
  useEffectEvent,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type MouseEvent,
  type ReactNode,
} from "react";
import { useRailFoldSpring } from "../railFoldSpring";
import { isWindowResizing } from "../shellResizeSettle";
import { RouteSidebarHandle } from "./RouteSidebarHandle";
import {
  resolveRouteSplitRoom,
  routeSplitRoomy,
  type RouteSplitRoom,
} from "./routeSplitLayout";
import { publishShownSidebar, retractShownSidebar } from "./shownSidebar";
import {
  setSidebarFolded,
  useSidebarFolded,
  useSidebarWidth,
  type SidebarPage,
} from "./sidebarPreferences";
import { SpaceChrome } from "./SpaceChrome";

/** What moved the sidebar last: the reader's fold, the room the canvas has or asks for, or the window's width. */
type FoldCause = "reader" | "canvas" | "resize";

const SidebarShownContext = createContext(false);

/** Whether the sidebar of the page this stands in shows, whichever page the window shows. */
export const useSidebarShown = () => useContext(SidebarShownContext);

const openRow =
  ':is([data-selected="true"], [aria-selected="true"], [aria-current="page"], [aria-current="true"])';

/**
 * A page with a sidebar: the sidebar on the window's chrome, the page's content on a card (the canvas) beside it.
 * Every page that has one is laid out here, at one shared width, so the canvas stands still between pages.
 *
 * The reader folds and resizes it at its seam, or folds it from the window bar. Where the canvas asks for more room
 * than the sidebar leaves (`canvasWants`), the sidebar gives way. Where the route is too narrow for both, one of them
 * takes the whole of it: the canvas once it shows something the reader opened (`canvasPage`), the sidebar until then.
 *
 * A fold plays the rail spring on the layout and the sidebar's own surface, with no render per frame. What the window's
 * width decides lands at once, with the width.
 */
export function RouteSplit({
  active = true,
  canvasPage,
  canvasWants,
  children,
  holdCanvas = false,
  label,
  minWidthOverride,
  page,
  sidebar,
}: {
  /** False while the page is kept mounted but another one shows. */
  active?: boolean;
  /** What the canvas shows, by any stable name; null while nothing is open in it. */
  canvasPage: string | null;
  /** The narrowest the canvas may get beside the sidebar, where it needs more than its usual minimum. */
  canvasWants?: number | undefined;
  children: ReactNode;
  /** Keeps the content's width while the reader folds the sidebar, so its text wraps once, at rest. */
  holdCanvas?: boolean;
  /** Names the sidebar. */
  label: string;
  /** The sidebar grows to at least this width while set, and returns to the reader's width after. */
  minWidthOverride?: number | undefined;
  page: SidebarPage;
  sidebar: ReactNode;
}) {
  const sidebarId = useId();
  const rootRef = useRef<HTMLDivElement>(null);
  const layoutRef = useRef<HTMLDivElement>(null);
  const contentRef = useRef<HTMLDivElement>(null);
  const width = useSidebarWidth();
  const folded = useSidebarFolded(page);
  const [room, setRoom] = useState<RouteSplitRoom>(routeSplitRoomy);
  const { crowded, single } = room;
  /** In a narrow route: the side the reader chose while this page was in the canvas. */
  const [chosen, setChosen] = useState<{ page: string | null; sidebar: boolean }>();
  const shown = single
    ? chosen?.page === canvasPage
      ? chosen.sidebar
      : canvasPage === null
    : !crowded && !folded;
  const grownWidth = Math.max(width, minWidthOverride ?? 0);

  const cause = useRef<FoldCause>("resize");
  const measure = useEffectEvent((why: FoldCause) => {
    const routeWidth = rootRef.current?.clientWidth ?? 0;
    if (routeWidth <= 0) return;
    const next = resolveRouteSplitRoom({
      canvasWants,
      previous: room,
      routeWidth,
      sidebarWidth: grownWidth,
    });
    if (next === room) return;
    cause.current = why;
    if (next.single !== single) setChosen(undefined);
    setRoom(next);
  });
  useLayoutEffect(() => {
    const root = rootRef.current;
    if (!active || !root) return undefined;
    measure("resize");
    if (typeof ResizeObserver === "undefined") return undefined;
    const observer = new ResizeObserver(() =>
      measure(isWindowResizing() ? "resize" : "canvas")
    );
    observer.observe(root);
    return () => observer.disconnect();
  }, [active]);
  useLayoutEffect(() => {
    if (active) measure("canvas");
  }, [active, canvasWants, grownWidth]);

  // One function for the page's whole visit: the window bar holds it.
  const toggleRef = useRef(() => {});
  toggleRef.current = () => {
    cause.current = "reader";
    if (single) setChosen({ page: canvasPage, sidebar: !shown });
    else if (!crowded) setSidebarFolded(page, !folded);
  };
  const toggleSidebar = useCallback(() => toggleRef.current(), []);

  // The canvas is the page's card: the outlet it stands in draws none (shell.css).
  useLayoutEffect(() => {
    const outlet = rootRef.current?.closest<HTMLElement>(".comma-route-outlet");
    if (!active || !outlet) return undefined;
    outlet.dataset.split = page;
    return () => {
      delete outlet.dataset.split;
    };
  }, [active, page]);
  useLayoutEffect(
    () => (active ? () => retractShownSidebar(sidebarId) : undefined),
    [active, sidebarId]
  );
  useLayoutEffect(() => {
    if (active)
      publishShownSidebar({
        controls: sidebarId,
        crowded,
        label,
        shown,
        toggle: toggleSidebar,
      });
  }, [active, crowded, label, shown, sidebarId, toggleSidebar]);

  const wasSingle = useRef(single);
  const moves = () => !single && !wasSingle.current && cause.current !== "resize";
  useLayoutEffect(() => {
    const content = contentRef.current;
    if (!content) return;
    if (shown) releaseWidth(content);
    else if (
      holdCanvas &&
      cause.current === "reader" &&
      moves() &&
      !isReducedMotionEnabled()
    ) {
      content.style.width = `${content.getBoundingClientRect().width}px`;
      content.dataset.held = "true";
    }
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- the hold starts and ends with the fold.
  }, [shown]);
  // React renders only the first value of the fold and of the growth; the springs write every later one.
  const [first] = useState({ fold: shown ? 0 : 1, grow: grownWidth > width ? 1 : 0 });
  useRailFoldSpring(!shown, {
    span: () => grownWidth,
    timing: () => (moves() ? { kind: "spring" } : { kind: "instant" }),
    write: (progress, phase) => {
      const layout = layoutRef.current;
      const surface = layout?.querySelector<HTMLElement>(
        ":scope > .comma-route-sidebar > .comma-route-sidebar-surface"
      );
      if (!layout || !surface) return;
      layout.style.setProperty("--comma-sidebar-fold", String(progress));
      if (phase === "rest") {
        delete layout.dataset.foldMoving;
        surface.style.removeProperty("--comma-sidebar-fold-progress");
        if (contentRef.current) releaseWidth(contentRef.current);
      } else {
        layout.dataset.foldMoving = "true";
        surface.style.setProperty("--comma-sidebar-fold-progress", String(progress));
      }
    },
  });
  // The width it returns from stays known while it shrinks.
  const [grownTo, setGrownTo] = useState(grownWidth);
  if (grownWidth > width && grownTo !== grownWidth) setGrownTo(grownWidth);
  useRailFoldSpring(grownWidth > width, {
    span: () => Math.abs(grownTo - width),
    timing: () => (shown && !single ? { kind: "spring" } : { kind: "instant" }),
    write: (progress) =>
      layoutRef.current?.style.setProperty("--comma-sidebar-grow", String(progress)),
  });
  useLayoutEffect(() => {
    wasSingle.current = single;
  }, [single]);

  // In a narrow route a press on the row that is already open shows it again: no new page arrives to do that.
  const revealOpenRow = (event: MouseEvent) => {
    if (!single || canvasPage === null || !(event.target instanceof Element)) return;
    if (event.target.closest("button") && !event.target.closest(`button${openRow}`))
      return;
    if (event.target.closest(openRow)) setChosen({ page: canvasPage, sidebar: false });
  };

  return (
    <div className="comma-route-split" data-page={page} ref={rootRef}>
      <div
        className="comma-route-split-layout"
        data-room={single ? "single" : "pair"}
        data-sidebar={shown ? "shown" : "folded"}
        data-testid="route-split"
        ref={layoutRef}
        style={
          {
            "--comma-sidebar-preferred": `${width}px`,
            "--comma-sidebar-grown": `${Math.max(grownTo, width)}px`,
            "--comma-sidebar-fold": first.fold,
            "--comma-sidebar-grow": first.grow,
          } as CSSProperties
        }
      >
        <aside
          aria-label={label}
          className="comma-route-sidebar"
          data-testid={`${page}-sidebar`}
          id={sidebarId}
          onClickCapture={revealOpenRow}
        >
          <SpaceChrome
            aria-hidden="true"
            className="comma-route-sidebar-line"
            data-testid={`${page}-sidebar-line`}
          />
          <SpaceChrome className="comma-route-sidebar-surface">{sidebar}</SpaceChrome>
        </aside>
        {single || crowded ? null : (
          <RouteSidebarHandle
            canvasWants={canvasWants}
            controls={sidebarId}
            folded={folded}
            label={label}
            minWidth={Math.max(shellLayout.sidebarMinWidth, minWidthOverride ?? 0)}
            onToggle={toggleSidebar}
            page={page}
          />
        )}
        <div className="comma-route-canvas" data-testid={`${page}-canvas`}>
          <div className="comma-route-canvas-content" ref={contentRef}>
            <SidebarShownContext.Provider value={shown}>
              {children}
            </SidebarShownContext.Provider>
          </div>
        </div>
      </div>
    </div>
  );
}

function releaseWidth(content: HTMLElement) {
  if (!content.dataset.held) return;
  content.style.removeProperty("width");
  delete content.dataset.held;
}
