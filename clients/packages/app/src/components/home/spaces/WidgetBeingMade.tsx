import type { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { motionWidgetGrid } from "@comma/ui/tokens";
import {
  createContext,
  useContext,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type ReactNode,
} from "react";
import type { HomeWidgetRecord } from "./homeLayoutModel";
import type { HomeWidgetView } from "./HomeWidgetGrid";
import type { HomeWidgetSize } from "./widgetGrid";
import { WidgetMaking } from "./widgetMaking";

/** The place of a page Comma is making, or could not make. */
export function askedView(
  { asked, title }: HomeWidgetRecord,
  {
    icon,
    onCancel,
    onRetry,
  }: {
    icon: ReactNode;
    onCancel: () => void;
    onRetry: () => void;
  },
  messages: ReturnType<typeof useCommaMessages>
): HomeWidgetView {
  const { failed, text } = asked!;
  const making = !failed;
  return {
    title: title ?? text,
    icon: making ? undefined : icon,
    making,
    oneSize: true,
    testId: failed ? "home-widget-failed" : "home-widget-making",
    renderBody: () =>
      failed ? (
        <output className="comma-widget-failed">
          <p className="comma-widget-text">{messages.home_widget_make_failed()}</p>
          <div>
            <Button hierarchy="secondary-gray" onPress={onRetry} size="small">
              {messages.tasks_try_again()}
            </Button>
            <Button hierarchy="tertiary-gray" onPress={onCancel} size="small">
              {messages.people_cancel()}
            </Button>
          </div>
        </output>
      ) : null,
  };
}

/** Tells the card that what it shows is still coming, so its skeleton stays. */
export const WidgetComingContext = createContext<(coming: boolean) => void>(() => {});

export function useWidgetComing(coming: boolean) {
  const tell = useContext(WidgetComingContext);
  // Before the frame is drawn: the skeleton never leaves an empty card behind.
  useLayoutEffect(() => {
    tell(coming);
    return () => tell(false);
  }, [coming, tell]);
}

/**
 * Drawn over the card while its page is only being read: the shape of one. It
 * fades as the page fades in.
 */
export function WidgetSkeleton({ leaving }: { leaving: boolean }) {
  return (
    <div
      aria-hidden
      className="comma-widget-skeleton"
      data-leaving={leaving || undefined}
      data-testid="home-widget-skeleton"
    >
      <span />
      <span />
      <span />
    </div>
  );
}

/** The lines of a grid between the card's edges, one unit a cell. */
function gridLines(columns: number, rows: number) {
  const down = Array.from({ length: columns - 1 }, (_, i) => `M${i + 1} 0V${rows}`);
  const across = Array.from({ length: rows - 1 }, (_, i) => `M0 ${i + 1}H${columns}`);
  return [...down, ...across].join("");
}

/**
 * Drawn over the card while Comma makes its page: a fine grid, on which lights
 * draw one layout after another (`widgetMaking.ts`). No words and no icon; what
 * it is is only said aloud. As its page `lands` the lights run together from
 * where they are and the card springs back with the page on it; one that could
 * not be made only fades (`leaving`).
 */
export function WidgetMakingGrid({
  id,
  lands,
  leaving,
  messages,
  size,
}: {
  id: string;
  lands: boolean;
  leaving: boolean;
  messages: Pick<ReturnType<typeof useCommaMessages>, "home_widget_making">;
  size: HomeWidgetSize;
}) {
  const node = useRef<HTMLDivElement>(null);
  const lines = useRef<SVGSVGElement>(null);
  const canvas = useRef<HTMLCanvasElement>(null);
  const making = useRef<WidgetMaking>(undefined);
  // The grid lands as it stood, whatever size its page takes.
  const [stood, setStood] = useState(size);
  if (!lands && stood !== size) setStood(size);

  useLayoutEffect(() => {
    const body = node.current!.parentElement!;
    const made = new WidgetMaking(
      {
        canvas: canvas.current!,
        lines: lines.current!,
        lift: body.parentElement!,
        page: () =>
          [...body.children].filter(
            (part): part is HTMLElement =>
              part instanceof HTMLElement && part !== node.current
          ),
      },
      context(canvas.current!),
      id
    );
    making.current = made;
    return () => {
      making.current = undefined;
      made.dispose();
    };
  }, [id]);
  useLayoutEffect(() => making.current!.resize(stood), [stood]);
  useLayoutEffect(() => {
    if (lands) making.current!.land();
  }, [lands]);

  const { columns } = motionWidgetGrid[stood === "small" ? "regular" : "large"];
  const { rows } = motionWidgetGrid;
  return (
    <div
      className="comma-widget-making"
      data-leaving={leaving || undefined}
      data-testid="home-widget-skeleton"
      ref={node}
      style={{ "--columns": columns, "--rows": rows } as CSSProperties}
    >
      <svg
        aria-hidden
        preserveAspectRatio="none"
        ref={lines}
        viewBox={`0 0 ${columns} ${rows}`}
      >
        <path d={gridLines(columns, rows)} />
      </svg>
      <canvas aria-hidden ref={canvas} />
      {lands || leaving ? null : (
        <output className="sr-only">{messages.home_widget_making()}</output>
      )}
    </div>
  );
}

const context = (canvas: HTMLCanvasElement) =>
  /jsdom/i.test(navigator.userAgent) ? null : canvas.getContext("2d");
