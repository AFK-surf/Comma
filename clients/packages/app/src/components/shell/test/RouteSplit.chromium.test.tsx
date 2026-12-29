import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { CommaI18nProvider } from "@comma/i18n/react";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock, type VirtualUiClock } from "@comma/ui/clock/virtual";
import { ContentHeader } from "@comma/ui/components/content-header";
import { shellLayout } from "@comma/ui/tokens";
import { useSyncExternalStore } from "react";
import { afterAll, afterEach, beforeAll, beforeEach, expect, it, vi } from "vitest";
import { ChatSidebarProvider } from "../../chat-sidebar/ChatSidebarContext";
import { CommaWebClientSettingsProvider } from "../../commaClientSettings";
import { HomeSpacesScope } from "../../homeSpacesFlag";
import { CommaAppShortcutsProvider } from "../../shortcuts/commaAppShortcuts";
import { WindowBar } from "../../WindowBar";
import { useWindowResizingFlag } from "../../shellResizeSettle";
import { RouteSplit } from "../RouteSplit";
import { SpaceChrome, SpaceChromeGround, SpaceChromeProvider } from "../SpaceChrome";

// The palette the bar opens reads the Session; no Session stands behind these pages.
vi.mock("../../search/CommandPaletteContext", () => ({
  useCommandPalette: () => ({ open: () => undefined }),
}));

let clock: VirtualUiClock;
let restoreClock: () => void;
beforeAll(() => {
  clock = createVirtualUiClock();
  restoreClock = installUiClock(clock);
});
afterAll(() => restoreClock());
beforeEach(() => localStorage.clear());
afterEach(() => {
  cleanup();
  localStorage.clear();
});

const RAIL = 44;
/** The chrome after the cards, at the window's end. */
const GUTTER = 4;

interface Asked {
  canvasPage?: string | null;
  canvasWants?: number;
  minWidthOverride?: number;
}

let asked: Asked = {};
let answer = () => {};
const useAsked = () =>
  useSyncExternalStore(
    (listener) => {
      answer = listener;
      return () => {};
    },
    () => asked
  );

function Page({ name }: { name: "inbox" | "people" }) {
  return (
    <RouteSplit
      canvasPage={null}
      label={name}
      page={name}
      sidebar={
        <SpaceChrome>
          <ContentHeader>
            <h3 style={{ flex: 1 }}>list</h3>
            <button type="button">filter</button>
          </ContentHeader>
        </SpaceChrome>
      }
      {...useAsked()}
    >
      <ContentHeader>
        <h2 style={{ flex: 1 }}>title</h2>
        <button type="button">last</button>
      </ContentHeader>
    </RouteSplit>
  );
}

function Resizing() {
  useWindowResizingFlag();
  return null;
}

/** The window bar over an icon rail's room and a routed page, as the app lays them out. */
async function renderShell(
  width: number,
  {
    platform,
    scheme = "auto",
    trafficLights = false,
  }: {
    platform?: "electron" | "web";
    scheme?: "auto" | "light" | "dark";
    trafficLights?: boolean;
  } = {}
) {
  asked = {};
  const resolvedPlatform = platform ?? (trafficLights ? "electron" : "web");
  installNativeBridgeMock({
    self: { role: "main-window", windowId: "win_main" },
    ...(resolvedPlatform === "electron"
      ? { os: trafficLights ? "macos" : "linux", platform: "electron" }
      : { platform: "web" }),
  });
  const rootRoute = createRootRoute({
    component: () => (
      <div
        className="comma-app-shell"
        data-testid="window"
        style={{
          display: "flex",
          height: 600,
          paddingRight: "var(--comma-window-gutter)",
          width: width + GUTTER,
        }}
      >
        <div
          className="comma-window-frame"
          style={{ display: "flex", flex: 1, flexDirection: "column", minWidth: 0 }}
        >
          <Resizing />
          <WindowBar />
          <div
            className="comma-content comma-content-split"
            data-chat-sidebar-open="false"
            style={{ display: "flex", flex: 1, marginLeft: RAIL, minHeight: 0 }}
          >
            <div
              className="comma-route-outlet"
              data-testid="outlet"
              style={{ display: "flex", flex: 1, minWidth: 0 }}
            >
              <Outlet />
            </div>
          </div>
        </div>
      </div>
    ),
  });
  const route = (path: string, component: () => React.ReactNode) =>
    createRoute({ component, getParentRoute: () => rootRoute, path });
  const router = createRouter({
    history: createMemoryHistory({ initialEntries: ["/inbox"] }),
    routeTree: rootRoute.addChildren([
      route("/inbox", () => <Page name="inbox" />),
      route("/people", () => <Page name="people" />),
      route("/tasks", () => (
        <ContentHeader>
          <h2 style={{ flex: 1 }}>title</h2>
        </ContentHeader>
      )),
    ]),
  });
  await router.load();
  render(
    <CommaI18nProvider>
      <CommaWebClientSettingsProvider>
        <CommaAppShortcutsProvider>
          <ChatSidebarProvider>
            <HomeSpacesScope enabled>
              <SpaceChromeProvider value={{ mode: scheme }}>
                <SpaceChromeGround />
                <RouterProvider router={router} />
              </SpaceChromeProvider>
            </HomeSpacesScope>
          </ChatSidebarProvider>
        </CommaAppShortcutsProvider>
      </CommaWebClientSettingsProvider>
    </CommaI18nProvider>
  );
  await frames(2);
  return {
    async ask(next: Asked) {
      asked = next;
      await act(async () => answer());
      await frames(60);
    },
    async go(to: string) {
      await act(() => router.navigate({ to }));
      await frames(2);
    },
    async resize(to: number) {
      await act(async () => {
        screen.getByTestId("window").style.width = `${to + GUTTER}px`;
      });
      await frames(2);
    },
  };
}

/** Moves the UI clock on, then lets the browser lay out and its resize observers answer. */
async function frames(count: number) {
  await act(async () => {
    clock.advanceFrames(count);
    // A newer observer is told after those that follow the sidebar have been.
    await new Promise<void>((done) => {
      const observer = new ResizeObserver(() => {
        observer.disconnect();
        done();
      });
      observer.observe(document.body);
    });
  });
}

const box = (element: Element) => element.getBoundingClientRect();
const split = () => screen.getByTestId("route-split");
const sidebar = (page = "inbox") => screen.getByTestId(`${page}-sidebar`);
const canvas = (page = "inbox") => screen.getByTestId(`${page}-canvas`);
const middle = (element: Element) => (box(element).top + box(element).bottom) / 2;
const back = () => screen.getByRole("button", { name: "Back" });
const title = () => box(screen.getByRole("heading", { name: "title" }));
const chatToggle = () => screen.getByTestId("chat-sidebar-toggle");
const toggle = () => screen.getByTestId("comma-page-sidebar-toggle");

it("gives every page's sidebar one width, so the canvas stands still between them", async () => {
  const shell = await renderShell(1200);
  expect(box(sidebar()).width).toBe(shellLayout.sidebarWidth);
  const before = box(canvas()).left;

  await act(async () => {
    screen
      .getByTestId("inbox-sidebar-handle")
      .dispatchEvent(
        new KeyboardEvent("keydown", { bubbles: true, key: "ArrowRight" })
      );
  });
  await frames(2);
  const resized = box(canvas()).left;
  expect(resized).toBe(before + 16);

  await shell.go("/people");
  expect(box(canvas("people")).left).toBe(resized);
});

/** The window bar's controls, by where each stands. */
const barPlaces = () =>
  [...screen.getByTestId("comma-window-bar").querySelectorAll("button")].map(
    (button) => [button.getAttribute("aria-label") ?? "search", box(button).left]
  );

it.each([
  // window-options.ts: the lights sit in a 72px slot (78px with leading inset) so
  // the green light has breathing room before the sidebar toggle.
  {
    first: 86,
    on: "macOS",
    platform: "electron" as const,
    showHistory: true,
    trafficLights: true,
  },
  // Without them the first button stands over the icon rail's middle.
  {
    first: (RAIL - 24) / 2,
    on: "desktop without traffic lights",
    platform: "electron" as const,
    showHistory: true,
    trafficLights: false,
  },
  // Web omits history arrows; the sidebar toggle stands alone over the icon rail's middle.
  {
    first: (RAIL - 24) / 2,
    on: "web",
    platform: "web" as const,
    showHistory: false,
    trafficLights: false,
  },
])(
  "keeps the bar's controls still over the cards on $on",
  async ({ first, platform, showHistory, trafficLights }) => {
    const shell = await renderShell(1200, { platform, trafficLights });
    const frame = box(screen.getByTestId("comma-window-bar"));
    const search = () => box(screen.getByTestId("comma-window-bar-search"));
    const check = (card: Element) => {
      expect(box(card).top - frame.top).toBe(42);
      const controls = [
        ...(showHistory ? [back()] : []),
        chatToggle(),
        screen.getByTestId("comma-window-bar-search"),
      ];
      for (const control of controls) expect(middle(control) - frame.top).toBe(22);
      expect(frame.right - box(chatToggle()).right).toBe(12);
      // The window's own middle, though the bar ends a gutter short of its end.
      expect((search().left + search().right) / 2).toBe(
        (box(screen.getByTestId("window")).left +
          box(screen.getByTestId("window")).right) /
          2
      );
      expect(search().width).toBe(400);
    };
    check(canvas());
    expect(box(toggle()).left - frame.left).toBe(first);
    if (showHistory) {
      expect(box(back()).left - box(toggle()).right).toBe(8);
      const forward = box(screen.getByRole("button", { name: "Forward" }));
      expect(forward.left - box(back()).right).toBe(4);
    } else {
      expect(screen.queryByRole("button", { name: "Back" })).toBeNull();
      expect(screen.queryByRole("button", { name: "Forward" })).toBeNull();
    }
    // The canvas's own header keeps nothing clear at either end.
    expect(title().left - box(canvas()).left).toBe(16);

    // A fold moves the card's edge alone.
    const [, ...others] = barPlaces();
    await act(async () => toggle().click());
    for (let i = 0; i < 60; i++) {
      await frames(1);
      expect(barPlaces().slice(1)).toEqual(others);
      expect(box(canvas()).top - frame.top).toBe(42);
    }
    expect(split()).toHaveAttribute("data-sidebar", "folded");
    expect(box(canvas()).left).toBe(RAIL);
    expect(box(toggle()).left - frame.left).toBe(first);
    expect(title().left - box(canvas()).left).toBe(16);
    check(canvas());

    // A page without a sidebar has no button; desktop history leads, web keeps leading empty.
    await shell.go("/tasks");
    expect(screen.queryByTestId("comma-page-sidebar-toggle")).toBeNull();
    if (showHistory) {
      expect(box(back()).left - frame.left).toBe(first);
    } else {
      expect(screen.queryByRole("button", { name: "Back" })).toBeNull();
    }
    check(screen.getByTestId("outlet"));

    // Each page keeps its own fold.
    await shell.go("/people");
    expect(split()).toHaveAttribute("data-sidebar", "shown");
  }
);

/** The sRGB pixel these CSS colours leave, painted one over the other. */
function painted(...layers: string[]) {
  const context = new OffscreenCanvas(1, 1).getContext("2d");
  if (!context) throw new Error("no 2d context");
  for (const layer of layers) {
    context.fillStyle = layer;
    context.fillRect(0, 0, 1, 1);
  }
  const [red = 0, green = 0, blue = 0] = context.getImageData(0, 0, 1, 1).data;
  return [red, green, blue];
}

/** WCAG 2's relative luminance of an sRGB pixel. */
function luminance(pixel: number[]) {
  const [red = 0, green = 0, blue = 0] = pixel.map((channel) => {
    const share = channel / 255;
    return share <= 0.04045 ? share / 12.92 : ((share + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * red + 0.7152 * green + 0.0722 * blue;
}

/** WCAG 2's contrast between two sRGB pixels. */
function contrast(a: number[], b: number[]) {
  const [one, other] = [luminance(a), luminance(b)];
  return (Math.max(one, other) + 0.05) / (Math.min(one, other) + 0.05);
}

it.each(["light", "dark"] as const)(
  "writes the search hint so it reads on the plain %s ground",
  async (scheme) => {
    await renderShell(1200, { scheme });
    const search = getComputedStyle(screen.getByTestId("comma-window-bar-search"));
    const field = [
      getComputedStyle(screen.getByTestId("comma-chrome-ground")).backgroundColor,
      search.backgroundColor,
    ];
    expect(
      contrast(painted(...field, search.color), painted(...field))
    ).toBeGreaterThanOrEqual(4.5);
  }
);

it("grows to what the page asks for, and returns to the reader's width", async () => {
  const shell = await renderShell(1200);
  await shell.ask({ minWidthOverride: 440 });
  expect(box(sidebar()).width).toBeCloseTo(440, 0);
  await shell.ask({});
  expect(box(sidebar()).width).toBeCloseTo(shellLayout.sidebarWidth, 0);
});

it("gives the canvas the room it asks for, and brings the sidebar back after", async () => {
  const shell = await renderShell(1100);
  await shell.ask({ canvasWants: 900 });
  expect(split()).toHaveAttribute("data-sidebar", "folded");
  expect(toggle()).toBeDisabled();
  await shell.ask({});
  expect(split()).toHaveAttribute("data-sidebar", "shown");
});

it("plays the fold where the room beside the right sidebar runs out, and lands with a window's own width", async () => {
  const shell = await renderShell(1200);
  await shell.ask({ canvasWants: 500 });
  await shell.resize(RAIL + shellLayout.sidebarWidth + 480);
  await frames(2);
  const width = box(sidebar()).width;
  expect(split()).toHaveAttribute("data-sidebar", "folded");
  expect(width).toBeGreaterThan(0);
  expect(width).toBeLessThan(shellLayout.sidebarWidth);
  await frames(60);
  expect(box(sidebar()).width).toBe(0);
  await shell.resize(1200);
  await frames(60);

  await act(async () => window.dispatchEvent(new Event("resize")));
  await shell.resize(RAIL + shellLayout.sidebarWidth + 480);
  expect(box(sidebar()).width).toBe(0);
});

it("shows the sidebar or the canvas alone where there is no room for two", async () => {
  const shell = await renderShell(1200);
  await shell.resize(700);
  expect(split()).toHaveAttribute("data-room", "single");
  expect(sidebar()).toBeVisible();
  expect(canvas()).not.toBeVisible();
  expect(box(sidebar()).width).toBe(700 - RAIL);

  await shell.ask({ canvasPage: "message" });
  expect(canvas()).toBeVisible();
  expect(sidebar()).not.toBeVisible();
  await act(async () => toggle().click());
  await frames(2);
  expect(sidebar()).toBeVisible();
});

/** A mouse drag on the seam, in steps the reader's hand would make. */
async function dragSeam(...steps: number[]) {
  const handle = screen.getByTestId("inbox-sidebar-handle");
  const y = middle(handle);
  let x = box(handle).left + box(handle).width / 2;
  const fire = (on: EventTarget, type: string, buttons: number) =>
    act(async () => {
      on.dispatchEvent(
        new PointerEvent(type, {
          bubbles: true,
          button: 0,
          buttons,
          clientX: x,
          clientY: y,
          isPrimary: true,
          pointerId: 7,
          pointerType: "mouse",
        })
      );
    });
  await fire(handle, "pointerdown", 1);
  for (const step of steps) {
    x += step;
    await fire(window, "pointermove", 1);
    await frames(1);
  }
  await fire(window, "pointerup", 0);
  await frames(40);
}

it("follows the seam while it is dragged, keeps the width, and folds past its end", async () => {
  await renderShell(1200);
  const start = box(sidebar()).width;
  await dragSeam(20, 20);
  expect(box(sidebar()).width).toBe(start + 40);

  // Pulled in past the fold's edge: away, and back at the width it had.
  await dragSeam(-60, -(start + 40 - 60 - (shellLayout.sidebarFoldWidth - 1)));
  expect(split()).toHaveAttribute("data-sidebar", "folded");
  await act(async () => toggle().click());
  await frames(60);
  expect(box(sidebar()).width).toBeCloseTo(start + 40, 0);

  // The next visit finds it as it was left.
  cleanup();
  await renderShell(1200);
  expect(box(sidebar()).width).toBe(start + 40);
});

const line = () => screen.getByTestId("inbox-sidebar-line");

it("parts the icon rail from the sidebar with a hairline, only while the sidebar stands", async () => {
  const shell = await renderShell(1200);
  expect(box(line()).left).toBe(RAIL);
  expect(box(line()).width).toBeLessThanOrEqual(1);
  expect(box(line()).top).toBe(box(sidebar()).top);
  expect(box(line()).bottom).toBe(box(canvas()).bottom);
  expect(getComputedStyle(line()).boxShadow).toMatch(/ 0\.5px 0px 0px 0px inset$/);
  expect(line()).toBeVisible();

  await act(async () => toggle().click());
  await frames(60);
  expect(line()).not.toBeVisible();
  await shell.go("/tasks");
  expect(screen.queryByTestId("inbox-sidebar-line")).toBeNull();
});

it("centers the sidebar resize handle on the main panel left edge and clamps when folded", async () => {
  await renderShell(1200);
  const h = box(screen.getByTestId("inbox-sidebar-handle"));
  const c = box(canvas());
  expect(h.left + h.width / 2).toBeCloseTo(c.left, 0);

  await act(async () => toggle().click());
  await frames(60);
  const folded = box(screen.getByTestId("inbox-sidebar-handle"));
  expect(folded.left).toBeCloseTo(RAIL, 0);
});
