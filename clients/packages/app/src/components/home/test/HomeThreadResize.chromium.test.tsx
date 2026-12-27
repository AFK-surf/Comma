import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { CommaI18nProvider } from "@comma/i18n/react";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock, type VirtualUiClock } from "@comma/ui/clock/virtual";
import {
  afterAll,
  afterEach,
  beforeAll,
  beforeEach,
  describe,
  expect,
  it,
  vi,
} from "vitest";
import {
  HomeRouterThreadProvider,
  useRouterThreadHost,
} from "../../router-threads/routerThreadHost";
import { HOME_THREAD_WIDTH_KEY } from "../../router-threads/homeThreadWidth";
import { HomeDesk } from "../HomeDesk";
import { HomeFirstPrinciples } from "../HomeFirstPrinciples";
import { HomeSpacesScope } from "../../homeSpacesFlag";
import { RouterThreadsOn } from "../../../test/routerThreadsOn";

// One clock for the file: Home's fold springs keep the frame loop of the clock they started on.
let clock: VirtualUiClock;
let restoreClock: () => void;
beforeAll(() => {
  clock = createVirtualUiClock();
  restoreClock = installUiClock(clock);
});
afterAll(() => restoreClock());
beforeEach(() => {
  localStorage.removeItem(HOME_THREAD_WIDTH_KEY);
});
afterEach(() => {
  cleanup();
  localStorage.removeItem(HOME_THREAD_WIDTH_KEY);
  vi.restoreAllMocks();
});

const target = { conversationId: "cnv_router", groupId: "grp_1", workspaceId: "wsp_1" };

function ThreadButtons() {
  const host = useRouterThreadHost();
  return (
    <>
      <button onClick={() => host?.open("root_1", { intent: "browse" })} type="button">
        open
      </button>
      <button onClick={() => host?.close()} type="button">
        close
      </button>
    </>
  );
}

const desk = () => document.querySelector<HTMLElement>(".comma-fp-desk")!;
const layout = () => document.querySelector<HTMLElement>(".comma-home-layout")!;

const classicGreetFolded = () => layout().getAttribute("data-greet-folded") === "true";

/** Each Home: whether Greeting has given way, and what it leaves the chat and the thread. */
const homes = [
  {
    chatRoom: () => desk().clientWidth - (classicGreetFolded() ? 0 : 300 + 16),
    drawerRoom: () => desk().clientWidth,
    greetFolded: classicGreetFolded,
    Home: HomeFirstPrinciples,
    homeSpaces: false,
  },
  {
    chatRoom: () => screen.getByTestId("home-canvas").clientWidth,
    drawerRoom: () => screen.getByTestId("home-canvas").clientWidth,
    greetFolded: () =>
      screen.getByTestId("route-split").getAttribute("data-sidebar") === "folded",
    Home: HomeDesk,
    homeSpaces: true,
  },
];
let home = homes[0]!;
/** The widest the docked thread goes: the chat keeps its floor. */
const widest = () => Math.min(640, Math.floor(home.chatRoom() - 441));

async function renderHome(width: number) {
  installNativeBridgeMock({ self: { role: "main-window", windowId: "win_main" } });
  const view = render(
    <div style={{ display: "flex", height: 700, width }}>
      <CommaI18nProvider>
        <RouterThreadsOn>
          <HomeRouterThreadProvider target={target}>
            <HomeSpacesScope enabled={home.homeSpaces}>
              <home.Home
                items={[]}
                onExecute={vi.fn()}
                renderRouterChat={() => <ThreadButtons />}
                workspaceId="wsp_1"
              />
            </HomeSpacesScope>
          </HomeRouterThreadProvider>
        </RouterThreadsOn>
      </CommaI18nProvider>
    </div>
  );
  await frames(12);
  return view;
}

async function frames(count: number) {
  for (let i = 0; i < count; i++) await act(async () => clock.advanceFrames(1));
  // What follows a measured width has followed it once a newer observer has been told.
  await act(measured);
}

const measured = () =>
  new Promise<void>((done) => {
    const observer = new ResizeObserver(() => {
      observer.disconnect();
      done();
    });
    observer.observe(document.body);
  });

async function openThread() {
  await act(async () => {
    screen.getByRole("button", { name: "open" }).click();
  });
  await frames(40);
}

const panel = () => document.querySelector<HTMLElement>("#comma-home-thread-panel")!;
const drawer = () => screen.getByTestId("home-thread-drawer");
const chatWidth = () =>
  document.querySelector<HTMLElement>(".comma-home-chat")!.getBoundingClientRect()
    .width;
/** The laid-out width (the drawer's slide transform adds float noise to its client rect). */
const width = (node: HTMLElement) => Number.parseFloat(getComputedStyle(node).width);

/** A mouse drag on `handle`, by `dx` per step; `finish` ends it, or it stays held. */
function pointer(handle: HTMLElement) {
  const start = handle.getBoundingClientRect();
  let x = start.left + start.width / 2;
  const y = start.top + start.height / 2;
  const fire = (on: EventTarget, type: string) =>
    on.dispatchEvent(
      new PointerEvent(type, {
        bubbles: true,
        button: 0,
        buttons: type === "pointerup" ? 0 : 1,
        clientX: x,
        clientY: y,
        isPrimary: true,
        pointerId: 7,
        pointerType: "mouse",
      })
    );
  return {
    async down() {
      await act(async () => fire(handle, "pointerdown"));
    },
    async moveTo(nextX: number) {
      x = nextX;
      await act(async () => fire(window, "pointermove"));
      await frames(1);
    },
    async moveBy(dx: number) {
      await this.moveTo(x + dx);
    },
    async up() {
      await act(async () => fire(window, "pointerup"));
      await frames(2);
    },
    async cancel() {
      await act(async () => fire(window, "pointercancel"));
      await frames(2);
    },
    get x() {
      return x;
    },
  };
}

async function press(handle: HTMLElement, key: string, shiftKey = false) {
  await act(async () => {
    handle.dispatchEvent(
      new KeyboardEvent("keydown", { bubbles: true, key, shiftKey })
    );
  });
  await frames(2);
}

describe.each(homes)("resizing Home's thread, Home Spaces $homeSpaces", (one) => {
  beforeEach(() => {
    home = one;
  });

  describe("its docked thread", () => {
    it("drags between 320px and the width that keeps the chat at 393px, and releases without a step", async () => {
      // Greeting beside the thread: the chat keeps 393px beside both.
      await renderHome(1200);
      await openThread();
      const handle = screen.getByTestId("home-thread-resize-handle");
      expect(width(panel())).toBeCloseTo(380, 0);
      // The handle is centred on the thread's leading edge.
      const box = handle.getBoundingClientRect();
      expect(box.left + box.width / 2).toBeCloseTo(
        panel().getBoundingClientRect().left,
        1
      );
      expect(handle).toHaveAttribute("role", "separator");
      expect(handle).toHaveAttribute("aria-orientation", "vertical");
      expect(handle).toHaveAttribute("aria-valuemin", "320");
      expect(handle).toHaveAttribute("aria-valuenow", "380");
      const max = widest();
      expect(handle).toHaveAttribute("aria-valuemax", String(max));

      const drag = pointer(handle);
      await drag.down();
      await drag.moveBy(-600);
      // Past the bound it holds at the bound, the chat at its floor.
      expect(width(panel())).toBeCloseTo(max, 2);
      expect(chatWidth()).toBeGreaterThanOrEqual(393);
      expect(
        document.querySelector('[data-testid="home-thread-resize-shield"]')
      ).not.toBeNull();
      // Turning back answers at once: no dead zone from the overshoot.
      await drag.moveBy(10);
      expect(width(panel())).toBeCloseTo(max - 10, 2);
      await drag.moveBy(-10);
      const held = width(panel());
      await drag.up();
      // Release commits what the drag showed: no step.
      expect(width(panel())).toBe(held);
      expect(localStorage.getItem(HOME_THREAD_WIDTH_KEY)).toBe(String(held));
      expect(handle).toHaveAttribute("aria-valuenow", String(held));
      expect(
        document.querySelector('[data-testid="home-thread-resize-shield"]')
      ).toBeNull();

      const narrow = pointer(handle);
      await narrow.down();
      await narrow.moveBy(800);
      expect(width(panel())).toBeCloseTo(320, 2);
      await narrow.moveBy(-12);
      expect(width(panel())).toBeCloseTo(332, 2);
      await narrow.moveBy(12);
      await narrow.up();
      expect(width(panel())).toBeCloseTo(320, 2);
      expect(localStorage.getItem(HOME_THREAD_WIDTH_KEY)).toBe("320");
    });

    it("puts the width back on Escape or a cancelled pointer, and restores 380px on double-click", async () => {
      localStorage.setItem(HOME_THREAD_WIDTH_KEY, "500");
      await renderHome(1400);
      await openThread();
      const handle = screen.getByTestId("home-thread-resize-handle");
      expect(width(panel())).toBeCloseTo(500, 2);

      const escaped = pointer(handle);
      await escaped.down();
      await escaped.moveBy(-60);
      expect(width(panel())).toBeCloseTo(560, 2);
      await act(async () => {
        window.dispatchEvent(
          new KeyboardEvent("keydown", { bubbles: true, key: "Escape" })
        );
      });
      await frames(2);
      expect(width(panel())).toBeCloseTo(500, 2);
      // The drag is over: the pointer moving on changes nothing.
      await escaped.moveBy(-60);
      expect(width(panel())).toBeCloseTo(500, 2);

      const cancelled = pointer(handle);
      await cancelled.down();
      await cancelled.moveBy(80);
      expect(width(panel())).toBeCloseTo(420, 2);
      await cancelled.cancel();
      expect(width(panel())).toBeCloseTo(500, 2);
      expect(localStorage.getItem(HOME_THREAD_WIDTH_KEY)).toBe("500");

      await act(async () => {
        handle.dispatchEvent(new MouseEvent("dblclick", { bubbles: true }));
      });
      await frames(2);
      expect(width(panel())).toBeCloseTo(380, 2);
      expect(localStorage.getItem(HOME_THREAD_WIDTH_KEY)).toBe("380");
    });

    it("steps by keyboard", async () => {
      await renderHome(1400);
      await openThread();
      const handle = screen.getByTestId("home-thread-resize-handle");
      const max = widest();

      await press(handle, "ArrowLeft");
      expect(width(panel())).toBeCloseTo(396, 2);
      await press(handle, "ArrowLeft", true);
      expect(width(panel())).toBeCloseTo(444, 2);
      await press(handle, "ArrowRight");
      expect(width(panel())).toBeCloseTo(428, 2);
      await press(handle, "End");
      expect(width(panel())).toBeCloseTo(max, 2);
      expect(handle).toHaveAttribute("aria-valuenow", String(max));
      await press(handle, "Home");
      expect(width(panel())).toBeCloseTo(320, 2);
      await press(handle, "Enter");
      expect(width(panel())).toBeCloseTo(380, 2);
      expect(localStorage.getItem(HOME_THREAD_WIDTH_KEY)).toBe("380");
    });

    it("restores the stored width, and bounds it by the route with Greeting folded", async () => {
      localStorage.setItem(HOME_THREAD_WIDTH_KEY, "640");
      // Too narrow for Greeting beside the thread: only the chat's floor bounds it.
      await renderHome(1000);
      await openThread();
      const expected = widest();
      expect(width(panel())).toBeCloseTo(expected, 2);
      expect(chatWidth()).toBeGreaterThanOrEqual(393);
      expect(screen.getByTestId("home-thread-resize-handle")).toHaveAttribute(
        "aria-valuemax",
        String(expected)
      );
    });

    it("removes the handle the moment the thread closes", async () => {
      await renderHome(1200);
      await openThread();
      expect(screen.getByTestId("home-thread-resize-handle")).toBeInTheDocument();
      await act(async () => {
        screen.getByRole("button", { name: "close" }).click();
      });
      expect(screen.queryByTestId("home-thread-resize-handle")).toBeNull();
    });

    it("keeps Greeting folded when the thread is dragged narrow, so it can be dragged wide again", async () => {
      // Room for the 380px thread or for Greeting beside it, not for both: Greeting folds as the thread opens.
      await renderHome(1100);
      await openThread();
      expect(home.greetFolded()).toBe(true);
      const handle = screen.getByTestId("home-thread-resize-handle");
      const max = widest();

      const narrow = pointer(handle);
      await narrow.down();
      await narrow.moveBy(400);
      await narrow.up();
      await frames(30);
      expect(width(panel())).toBeCloseTo(320, 2);
      // The narrower thread does not bring Greeting back into the chat's room.
      expect(home.greetFolded()).toBe(true);
      expect(handle).toHaveAttribute("aria-valuemax", String(max));

      const wide = pointer(handle);
      await wide.down();
      await wide.moveBy(-60);
      expect(width(panel())).toBeCloseTo(380, 2);
      await wide.moveBy(-1000);
      await wide.up();
      expect(width(panel())).toBeCloseTo(max, 2);
      expect(localStorage.getItem(HOME_THREAD_WIDTH_KEY)).toBe(String(max));
    });

    it("takes a press that moves less than 3px for a click, not a drag", async () => {
      await renderHome(1200);
      await openThread();
      const handle = screen.getByTestId("home-thread-resize-handle");
      const click = pointer(handle);
      await click.down();
      await click.moveBy(-2);
      expect(
        document.querySelector('[data-testid="home-thread-resize-shield"]')
      ).toBeNull();
      await click.up();
      expect(width(panel())).toBeCloseTo(380, 2);
      expect(localStorage.getItem(HOME_THREAD_WIDTH_KEY)).toBeNull();
    });
  });

  describe("its thread drawer", () => {
    it("resizes the open drawer from its inner edge and releases without a step", async () => {
      await renderHome(780);
      await openThread();
      expect(screen.queryByTestId("home-thread-resize-handle")).toBeNull();
      expect(drawer()).toHaveAttribute("data-open", "true");
      const handle = screen.getByTestId("home-thread-drawer-resize-handle");
      expect(width(drawer())).toBeCloseTo(380, 2);

      const drag = pointer(handle);
      await drag.down();
      await drag.moveBy(-1000);
      const max = Math.min(640, home.drawerRoom() - 32);
      expect(width(drawer())).toBeCloseTo(max, 2);
      await drag.moveBy(40);
      expect(width(drawer())).toBeCloseTo(max - 40, 2);
      const shown = width(drawer());
      await drag.up();
      expect(width(drawer())).toBe(shown);
      expect(localStorage.getItem(HOME_THREAD_WIDTH_KEY)).toBe(String(max - 40));

      // It narrows to 320px and stays a drawer on release.
      const narrow = pointer(handle);
      await narrow.down();
      await narrow.moveBy(1000);
      expect(width(drawer())).toBeCloseTo(320, 2);
      const narrowest = width(drawer());
      await narrow.up();
      expect(drawer()).toHaveAttribute("data-open", "true");
      expect(screen.queryByTestId("home-thread-resize-handle")).toBeNull();
      expect(width(drawer())).toBe(narrowest);
      expect(localStorage.getItem(HOME_THREAD_WIDTH_KEY)).toBe("320");

      // A closing drawer offers no edge.
      await act(async () => {
        screen.getByRole("button", { name: "close" }).click();
      });
      expect(screen.queryByTestId("home-thread-drawer-resize-handle")).toBeNull();
    });
  });
});
