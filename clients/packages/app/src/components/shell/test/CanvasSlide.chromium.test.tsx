import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import { ContentHeader } from "@comma/ui/components/content-header";
import { RightSidebar } from "@comma/ui/components/right-sidebar";
import { useRef, useState, type CSSProperties } from "react";
import { afterEach, beforeEach, expect, it } from "vitest";
import { page } from "vitest/browser";
import { HomeSpacesScope } from "../../homeSpacesFlag";
import { CanvasSlide } from "../CanvasSlide";

beforeEach(() => page.viewport(1200, 600));
afterEach(() => {
  cleanup();
  delete document.documentElement.dataset.commaReducedMotion;
});

const SIDEBAR = 360;
const WIDTH = 1100;

/** A page without a sidebar of its own, its card beside the right sidebar, as AppLayout lays them out. */
function Shell() {
  const [open, setOpen] = useState(false);
  const root = useRef<HTMLElement>(null);
  return (
    <>
      <div
        className="comma-app-shell comma-window-frame"
        style={{ display: "flex", height: 500, width: WIDTH }}
      >
        <section
          className="comma-content comma-content-split relative flex min-h-0 min-w-0 flex-1"
          data-chat-sidebar-open={open}
          ref={root}
        >
          <CanvasSlide open={open} root={root}>
            <div
              className="comma-route-outlet relative flex min-w-0 flex-1 overflow-clip bg-main-panel-bg"
              data-testid="card"
            >
              <section className="comma-chat-route flex min-w-0 flex-1 flex-col">
                <ContentHeader data-testid="header">
                  <h1 style={{ flex: 1 }}>title</h1>
                  <button type="button">last</button>
                </ContentHeader>
                <p data-testid="words" style={{ margin: "0 auto", width: 300 }}>
                  words
                </p>
              </section>
              <div className="comma-router-floating-layer">
                <i
                  data-testid="router"
                  style={{ bottom: 0, position: "absolute", right: 16, width: 44 }}
                />
              </div>
            </div>
            <RightSidebar
              activeTab="a"
              ariaLabel="Chat"
              data-testid="sidebar"
              hostClampsRenderedWidth
              onTabChange={() => {}}
              onWidthChange={() => {}}
              open={open}
              style={{ "--comma-primary-content-min-width": "240px" } as CSSProperties}
              tabs={[]}
              width={SIDEBAR}
            />
          </CanvasSlide>
        </section>
      </div>
      <button onClick={() => setOpen(!open)} type="button">
        toggle
      </button>
    </>
  );
}

const right = (id: string) => screen.getByTestId(id).getBoundingClientRect().right;
const read = () => ({
  last: screen.getByRole("button", { name: "last" }).getBoundingClientRect().right,
  router: right("router"),
  title: screen.getByRole("heading").getBoundingClientRect().left,
  words: right("words"),
});
/** Where the sidebar's surface is drawn from: the card's edge is a gutter short of it. */
const surface = () =>
  screen.getByTestId("sidebar").firstElementChild!.getBoundingClientRect().left;
/** Whether the card is drawn there: what its edge cuts off is not hit. */
const onCard = (x: number) =>
  document.elementsFromPoint(x, 300).includes(screen.getByTestId("card"));
/** Holds everything that moves at this share of its time. */
const at = (share: number) => {
  for (const animation of document.getAnimations()) {
    animation.pause();
    animation.currentTime =
      Number(animation.effect!.getComputedTiming().duration) * share;
  }
};
const finish = () =>
  act(async () => document.getAnimations().forEach((a) => a.finish()));
/** The browser has laid out and told its resize observers. */
const laidOut = () =>
  new Promise<void>((done) => {
    const observer = new ResizeObserver(() => {
      observer.disconnect();
      done();
    });
    observer.observe(document.body);
  });
const toggle = () =>
  act(async () => screen.getByRole("button", { name: "toggle" }).click());

it("draws the card's edge and what stands by it from where they were, all the way with the right sidebar", async () => {
  render(
    <HomeSpacesScope enabled>
      <Shell />
    </HomeSpacesScope>
  );
  await finish();
  const closed = read();
  const shift = SIDEBAR + 8;

  await toggle();
  at(0);
  expect(read()).toEqual(closed);
  expect(onCard(WIDTH - 20)).toBe(true);
  for (const share of [0.2, 0.5]) {
    at(share);
    const gone = WIDTH + 8 - surface();
    expect(gone).toBeGreaterThan(0);
    expect(closed.last - read().last).toBeCloseTo(gone, 0);
    expect(closed.router - read().router).toBeCloseTo(gone, 0);
    expect(closed.words - read().words).toBeCloseTo(gone / 2, 0);
    expect(read().title).toBe(closed.title);
    expect(onCard(surface() - 8 - 3)).toBe(true);
    expect(onCard(surface() - 8 + 3)).toBe(false);
  }

  // Turned back half way, all go on from where they are drawn.
  const half = read();
  const edge = surface();
  await toggle();
  at(0);
  expect(surface()).toBeCloseTo(edge, 0);
  expect(read().last).toBeCloseTo(half.last, 0);
  expect(read().words).toBeCloseTo(half.words, 0);
  expect(onCard(edge - 8 - 3)).toBe(true);
  expect(onCard(edge - 8 + 3)).toBe(false);
  await finish();
  expect(read()).toEqual(closed);

  await toggle();
  await finish();
  expect(closed.last - read().last).toBe(shift);
  expect(right("card")).toBe(WIDTH - shift);
  expect(right("header")).toBe(WIDTH - shift);
});

it("lays the page out once for the whole slide", async () => {
  render(
    <HomeSpacesScope enabled>
      <Shell />
    </HomeSpacesScope>
  );
  await finish();
  const sizes: number[] = [];
  const observer = new ResizeObserver(([entry]) =>
    sizes.push(entry!.contentRect.width)
  );
  observer.observe(screen.getByTestId("router").parentElement!);
  await laidOut();
  expect(sizes).toEqual([WIDTH]);
  await toggle();
  for (const share of [0, 0.25, 0.5, 0.75]) {
    at(share);
    await laidOut();
  }
  await finish();
  await laidOut();
  observer.disconnect();
  expect(sizes).toEqual([WIDTH, WIDTH - SIDEBAR - 8]);
});

it("lands at once with motion reduced", async () => {
  document.documentElement.dataset.commaReducedMotion = "true";
  render(
    <HomeSpacesScope enabled>
      <Shell />
    </HomeSpacesScope>
  );
  await toggle();
  expect(document.getAnimations()).toHaveLength(0);
  expect(right("card")).toBe(WIDTH - SIDEBAR - 8);
});
