import { renderWithLocale } from "../../../../test/renderWithLocale";
import {
  CoreProvider,
  type CoreClient,
  type HomeLayoutValue,
} from "@comma/core-client";
import { HomeSpacesScope } from "../../../homeSpacesFlag";
import { CommaAuthContext } from "../../../auth-context";
import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { CommaI18nProvider } from "@comma/i18n/react";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import { act, cleanup, render, screen, within } from "@comma/test-utils/render";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock, type VirtualUiClock } from "@comma/ui/clock/virtual";
import { Toaster } from "@comma/ui/components/toast";
import { useState } from "react";
import { afterAll, afterEach, beforeAll, beforeEach, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { CommaAppearanceProvider } from "../../../commaAppearance";
import { StaticCommaClientSettingsProvider } from "../../../commaClientSettings";
import { SpaceChrome, SpaceChromeFrame } from "../../../shell/SpaceChrome";
import { WebIntroCard } from "../../../web-intro/WebIntroCard";
import { plainSpaceTheme } from "../../theme/spaceThemeMath";
import { createMemoryHomeLayout, type HomeLayoutAdapter } from "../homeLayoutAdapter";
import { homeLayoutKey } from "../homeLayoutAdapter";
import {
  emptyHomeLayout,
  homeDefaultSpaceId,
  homeSpaceNameLimit,
  type HomeLayoutAction,
  type HomeWidgetRecord,
} from "../homeLayoutModel";
import type { HomeWidgetView } from "../HomeWidgetGrid";
import { ComposerDocks } from "../../../chat/conversation/ConversationView";
import { ChatTaskPanel } from "../../../chat/tasks/ChatTaskPanel";
import { HomeSpaces } from "../HomeSpaces";
import {
  useWidgetFocus,
  writeWidgetDock,
  writeWidgetFocus,
  type WidgetFocus,
} from "../widgetFocus";
import type { SendToComma } from "../widgetRequest";

let clock: VirtualUiClock;
let restoreClock: () => void;
beforeAll(() => {
  clock = createVirtualUiClock();
  restoreClock = installUiClock(clock);
});
afterAll(() => restoreClock());
beforeEach(async () => {
  asked.mockClear();
  refreshed.mockClear();
  await page.viewport(900, 800);
});
afterEach(() => {
  cleanup();
  delete document.documentElement.dataset.commaReducedMotion;
});

/** Home's own inset at each side, over which its pages reach (route-split.css). */
const width = 332;
const inset = { start: 4, end: 12 };

vi.mock("@tanstack/react-router", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@tanstack/react-router")>()),
  useNavigate: () => () => {},
}));

const kept = (id: string, spaceId = homeDefaultSpaceId): HomeWidgetRecord => ({
  id,
  spaceId,
  kind: "custom_ui",
  size: "small",
  kept: true,
  title: id,
  ui: { part: {} as never, groupId: "group" },
});
const pages: HomeLayoutAction[] = [
  { type: "widget.add", widget: kept("Checks") },
  { type: "widget.add", widget: kept("Weather") },
];
const work: HomeLayoutAction = { type: "space.create", id: "work", name: "Work" };

const opened = vi.fn();
const Form = () => (
  <>
    <label htmlFor="agree">Agree</label>
    <input id="agree" type="checkbox" />
    <select aria-label="City">
      <option>Oslo</option>
    </select>
    <textarea aria-label="Note" rows={1} />
    <div role="tablist">
      <div aria-selected role="tab" tabIndex={0}>
        Today
      </div>
    </div>
    <div aria-checked={false} aria-label="Alerts" role="switch" tabIndex={0}>
      Off
    </div>
  </>
);
const viewOf = (widget: HomeWidgetRecord): HomeWidgetView | undefined =>
  widget.kind === "builtin"
    ? undefined
    : {
        title: widget.title ?? widget.asked?.text ?? widget.id,
        making: widget.asked !== undefined && !widget.ui,
        updatedAt: clock.now(),
        ...(widget.id === "Form" ? { open: opened, oneSize: true } : {}),
        renderBody: (size) =>
          widget.id === "Form" ? (
            <Form />
          ) : widget.id === "Long" && size === "large" ? (
            <div style={{ height: 230 }}>Long large</div>
          ) : widget.ui ? (
            <p>{`${widget.id} ${size}`}</p>
          ) : null,
      };

function Home({ layout }: { layout: HomeLayoutAdapter }) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <SpaceChromeFrame>
        <SpaceChrome
          style={{
            boxSizing: "border-box",
            display: "flex",
            height: 700,
            paddingInline: `${inset.start}px ${inset.end}px`,
            width,
          }}
        >
          <HomeSpaces
            active
            date="Tuesday, December 8"
            decide={{
              label: "2 to decide",
              title: "To decide",
              open,
              view: <button type="button">Reply</button>,
              onOpen: () => setOpen(true),
              onClose: () => setOpen(false),
            }}
            draftKey="test"
            greeting="Good morning"
            layout={layout}
            loops={[]}
            onAsk={asked}
            strip={null}
            viewOf={viewOf}
          />
        </SpaceChrome>
      </SpaceChromeFrame>
      <Toaster />
    </>
  );
}
const asked = vi.fn<SendToComma>();
const refreshed = vi.fn<(id: string) => Promise<void>>(async () => undefined);

async function home(...actions: HomeLayoutAction[]) {
  const base = createMemoryHomeLayout(emptyHomeLayout);
  const listeners = new Set<() => void>();
  let refreshing: ReadonlySet<string> = new Set();
  const layout: HomeLayoutAdapter = {
    ...base,
    subscribe(listener) {
      listeners.add(listener);
      const off = base.subscribe(listener);
      return () => {
        listeners.delete(listener);
        off();
      };
    },
    refreshingIds: () => refreshing,
    refreshWidget: async (id) => {
      refreshing = new Set([...refreshing, id]);
      for (const listener of listeners) listener();
      await refreshed(id);
    },
  };
  for (const action of actions) layout.dispatch(action);
  layout.dispatch({ type: "space.activate", id: homeDefaultSpaceId });
  const { switchLocale: setLocale } = renderWithLocale(<Home layout={layout} />);
  await frames(60);
  return Object.assign(layout, { setLocale });
}

/** Moves the UI clock on, then lets the browser lay out and its resize observers answer. */
async function frames(count: number) {
  await act(async () => {
    clock.advanceFrames(count);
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
const card = (name: string) => screen.getByRole("listitem", { name });
const left = (element: Element) => box(element).left - box(side()).left;
const side = () => screen.getByTestId("fp-greeting-column");
const press = async (name: string | RegExp, role: "button" | "menuitem" = "button") => {
  await act(() => userEvent.click(screen.getByRole(role, { name })));
  await frames(2);
};
/** The menu a right click on a widget opens, and one of its rows. */
const choose = async (widget: string, row: string) => {
  await act(() => userEvent.click(card(widget), { button: "right" }));
  await frames(2);
  const menu = screen.getByTestId("home-widget-menu");
  await act(() => userEvent.click(within(menu).getByText(row, { exact: true })));
  await frames(60);
};

it("gives a widget the whole row and back, from a right click on it", async () => {
  await home(...pages);
  const cell = box(card("Weather")).width;
  expect(box(card("Checks")).top).toBe(box(card("Weather")).top);

  await choose("Weather", "Large");
  expect(box(card("Weather")).width).toBeCloseTo(cell * 2 + 12, 0);
  expect(box(card("Checks")).top).toBeGreaterThanOrEqual(box(card("Weather")).bottom);
  expect(screen.getByText("Weather large")).toBeVisible();

  const menu = await rightClick("Weather");
  const sizes = within(menu).getAllByRole("menuitemradio");
  expect(sizes.map((row) => [row.textContent, row.ariaChecked])).toEqual([
    ["Small", "false"],
    ["Medium", "false"],
    ["Large", "true"],
  ]);
  await act(() => userEvent.click(sizes[0]!));
  await frames(60);
  expect(box(card("Weather")).width).toBeCloseTo(cell, 0);
  expect(box(card("Weather")).height).toBeCloseTo(cell, 0);
});

const rightClick = async (name: string) => {
  await act(() => userEvent.click(card(name), { button: "right" }));
  await frames(20);
  return screen.getByTestId("home-widget-menu");
};

it("opens a widget's menu under it with all of the widget in sight, and over it at the foot", async () => {
  const many = Array.from({ length: 6 }, (_, index) => kept(`Page ${index}`)).map(
    (widget): HomeLayoutAction => ({
      type: "widget.add",
      widget: { ...widget, size: "large" },
    })
  );
  await home(...many);
  const scroller = card("Page 5").closest("[data-space-scroll]")!;

  const under = await rightClick("Page 5");
  expect(box(under).top).toBeGreaterThanOrEqual(box(card("Page 5")).bottom);
  expect(box(under).left).toBeGreaterThanOrEqual(box(card("Page 5")).left);
  expect(box(under).right).toBeLessThanOrEqual(box(card("Page 5")).right);
  await act(() => userEvent.keyboard("{Escape}"));
  await frames(60);

  // The last one is cut off by the foot of the page.
  await act(async () => scroller.scrollTo({ top: 0 }));
  const cut = screen
    .getAllByRole("listitem")
    .find((item) => box(item).bottom > box(scroller).bottom)!;
  const name = cut.getAttribute("aria-label")!;
  const menu = await rightClick(name);
  expect(box(card(name)).bottom).toBeLessThanOrEqual(box(scroller).bottom);
  const over = box(menu).bottom <= box(card(name)).top;
  const below = box(menu).top >= box(card(name)).bottom;
  expect(over || below).toBe(true);
  expect(box(menu).bottom).toBeLessThanOrEqual(window.innerHeight);
});

it("lets nothing behind the open menu be pressed: a press there closes it", async () => {
  await home(
    { type: "widget.add", widget: { ...kept("Form"), size: "large" } },
    ...pages
  );
  opened.mockClear();
  const title = screen.getByRole("button", { name: "Form" });
  await rightClick("Weather");
  const at = box(title);
  const hit = document.elementFromPoint(at.left + 4, at.top + 4)!;
  expect(card("Form").contains(hit)).toBe(false);
  // Closed as the button goes down: it comes up over what was behind.
  await act(() =>
    userEvent.click(hit, {
      force: true,
      position: { x: at.left + 4, y: at.top + 4 },
    })
  );
  await frames(60);
  expect(screen.queryByTestId("home-widget-spotlight")).toBeNull();
  expect(opened).not.toHaveBeenCalled();
  await act(() => userEvent.click(title));
  expect(opened).toHaveBeenCalledOnce();
});

it("draws the widget replied to over the composer too, and says when it was new", async () => {
  await home(...pages);
  const slot = document.body.appendChild(document.createElement("div"));
  await act(async () => writeWidgetDock("test", slot));
  const menu = await rightClick("Weather");
  expect(within(menu).getByText("Updated just now")).toBeVisible();
  await act(() => userEvent.click(within(menu).getByText("Reply")));
  await frames(60);
  expect(within(slot).getByText("Weather small")).toBeVisible();
  expect(card("Weather")).toBeVisible();
  // As on Home, however wide the chat is.
  const docked = within(slot).getByTestId("home-widget-docked");
  expect(box(docked)).toMatchObject({ width: 158, height: 158 });
  await choose("Weather", "Large");
  expect(within(slot).getByText("Weather large")).toBeVisible();
  expect(box(docked).width).toBe(328);
  // Closing focus while dock is still mounted (ComposerModeSlot's exit fold)
  // keeps the docked card portal populated until dock unmounts.
  await act(async () => writeWidgetFocus("test", undefined));
  expect(within(slot).getByTestId("home-widget-docked")).toBeVisible();
  await act(async () => writeWidgetDock("test", undefined));
  expect(slot).toBeEmptyDOMElement();
  slot.remove();
});

it("silently refreshes a widget in place without sending a chat message", async () => {
  await home(...pages);
  await choose("Weather", "Refresh");
  expect(refreshed).toHaveBeenCalledOnce();
  expect(refreshed).toHaveBeenCalledWith("Weather");
  expect(asked).not.toHaveBeenCalled();
  expect(
    within(card("Weather")).getByRole("status", { name: "Refresh" })
  ).toBeInTheDocument();
});

it("keeps what is written about in sight when Home has no more of it", async () => {
  const layout = await home(...pages);
  const slot = document.body.appendChild(document.createElement("div"));
  await act(async () => writeWidgetDock("test", slot));
  await choose("Weather", "Reply");
  await act(async () =>
    layout.dispatch({ type: "widget.remove", id: "Weather", at: clock.now() })
  );
  await frames(2);
  expect(screen.queryByRole("listitem", { name: "Weather" })).toBeNull();
  expect(within(slot).getByText("Weather small")).toBeVisible();
  await act(async () => {
    writeWidgetFocus("test", undefined);
    writeWidgetDock("test", undefined);
  });
  slot.remove();
});

it("edits the layout of the Space whose menu it is, and offers none where nothing stands", async () => {
  const layout = await home(
    ...pages,
    work,
    {
      type: "widget.add",
      widget: kept("Plan", "work"),
    },
    { type: "space.create", id: "bare", name: "Bare" }
  );
  const menuOf = async (index: number) => {
    const dot = screen.getAllByTestId("home-space-dot")[index]!;
    await act(() => userEvent.click(dot, { button: "right" }));
    await frames(20);
    return within(screen.getByTestId("home-space-menu"));
  };
  await act(async () => (await menuOf(0)).getByText("Edit layout").click());
  await frames(60);
  expect(screen.getByTestId("home-space-edit-done")).toBeVisible();
  // The other Space's is not being edited: it begins there.
  await act(async () => (await menuOf(1)).getByText("Edit layout").click());
  await frames(60);
  expect(layout.state().activeSpaceId).toBe("work");
  expect(
    within(card("Plan")).getByRole("button", { name: "Remove Plan" })
  ).toBeVisible();
  const bare = await menuOf(2);
  expect(bare.getByText("Rename")).toBeVisible();
  expect(bare.queryByText("Edit layout")).toBeNull();
});

/** The notice's Undo, once the notice is drawn: it comes a task after it is asked for. */
const noticed = () =>
  new Promise<HTMLElement>((done) => {
    const look = () => {
      const undo = screen.queryAllByRole("button", { name: "Undo" })[0];
      if (!undo) return;
      watch.disconnect();
      done(undo);
    };
    const watch = new MutationObserver(look);
    watch.observe(document.body, { childList: true, subtree: true });
    look();
  });

it("puts back only the widget taken off: one sent to another Space since stays there", async () => {
  const layout = await home(...pages, work);
  await choose("Weather", "Remove");
  const undo = await noticed();
  await act(async () =>
    layout.dispatch({
      type: "widgets.arrange",
      spaceId: "work",
      places: [{ id: "Checks", size: "small" }],
    })
  );
  await frames(20);
  for (const animation of document.getAnimations()) animation.finish();
  await act(() => userEvent.click(undo));
  await frames(60);
  const standing = (id: string) =>
    layout
      .state()
      .widgets.filter((one) => one.spaceId === id && one.removedAt === undefined)
      .map((one) => one.id);
  expect(standing(homeDefaultSpaceId)).toEqual(["Weather"]);
  expect(standing("work")).toEqual(["Checks"]);
});

it("takes a widget off from a right click, and Undo puts it back where it was", async () => {
  const { setLocale } = await home(...pages);
  const before = box(card("Weather"));
  await choose("Weather", "Remove");
  expect(screen.queryByRole("listitem", { name: "Weather" })).toBeNull();
  const undo = await noticed();
  setLocale("zh-CN");
  expect(screen.getByText("已移除“Weather”")).toBeInTheDocument();
  expect(screen.getByRole("button", { name: "撤销" })).toBe(undo);
  setLocale("en");
  expect(screen.getByRole("button", { name: "Undo" })).toBe(undo);
  // The notice has slid in: a press does not chase it.
  for (const animation of document.getAnimations()) animation.finish();
  await act(() => userEvent.click(undo));
  await frames(60);
  expect(box(card("Weather"))).toMatchObject({ left: before.left, top: before.top });
});

const openCreate = async () => {
  await act(() => userEvent.click(screen.getByTestId("home-space-add")));
  await frames(2);
  await press("New Space", "menuitem");
};

it("keeps the same room round a menu's rows on every side", async () => {
  await home(...pages);
  await act(() => userEvent.click(screen.getByTestId("home-space-add")));
  await frames(60);
  for (const animation of document.getAnimations()) animation.finish();
  const menu = box(screen.getByRole("menu"));
  const rows = screen
    .getAllByRole("menuitem")
    .map((item) =>
      box(item.querySelector<HTMLElement>("[data-slot='menu-item-content']")!)
    );
  const first = rows[0]!;
  const last = rows.at(-1)!;
  const room = first.left - menu.left;
  expect(room).toBeGreaterThan(0);
  expect(menu.right - first.right).toBeCloseTo(room, 0);
  expect(first.top - menu.top).toBeCloseTo(room, 0);
  expect(menu.bottom - last.bottom).toBeCloseTo(room, 0);
});

it("goes one level deeper for a new Space, and turns round from wherever it is", async () => {
  await home(...pages);
  await openCreate();
  const pane = screen.getByTestId("home-pane-create");
  const coming: number[] = [];
  for (let i = 0; i < 6; i += 1) {
    coming.push(left(pane));
    await frames(1);
  }
  // In from the right, never back, with its width as it will be.
  expect(coming[0]).toBeGreaterThan(0);
  expect(coming).toEqual(coming.toSorted((a, b) => b - a));
  expect(box(pane).width).toBeCloseTo(width, 0);

  const turned = left(pane);
  await act(() => userEvent.keyboard("{Escape}"));
  await frames(1);
  // Not from its end: it goes on from where it was, and out the way it came.
  expect(Math.abs(left(pane) - turned)).toBeLessThan(width / 4);
  await frames(80);
  expect(screen.queryByTestId("home-pane-create")).toBeNull();
  expect(left(card("Weather"))).toBeGreaterThanOrEqual(0);
  expect(card("Weather")).toBeVisible();
});

it("fades and does not travel for a reader who asked for less motion", async () => {
  document.documentElement.dataset.commaReducedMotion = "true";
  await home(...pages);
  const under = card("Weather");
  await press("2 to decide");
  const pane = screen.getByTestId("home-pane-decide");
  for (let i = 0; i < 8; i += 1) {
    expect(left(pane)).toBe(0);
    await frames(1);
  }
  await frames(60);
  expect(pane).toBeVisible();
  expect(under).not.toBeVisible();
});

it("makes a Space where it is named, and it stands there when it is made", async () => {
  const layout = await home(...pages);
  await openCreate();
  await frames(60);
  await act(() => userEvent.fill(screen.getByTestId("home-space-name"), "Trip"));
  await press("Create Space");
  await frames(80);
  expect(layout.state().spaces.map(({ name }) => name)).toEqual(["", "Trip"]);
  expect(screen.getByTestId("fp-greeting-title")).toHaveTextContent("Trip");
  expect(screen.queryByTestId("home-pane-create")).toBeNull();
  expect(screen.getAllByTestId("home-space-dot")).toHaveLength(2);
});

const fire = (target: EventTarget, type: string, x: number, y: number) =>
  act(async () => {
    target.dispatchEvent(
      new PointerEvent(type, {
        bubbles: true,
        button: type === "pointermove" ? -1 : 0,
        buttons: type === "pointerup" ? 0 : 1,
        cancelable: true,
        clientX: x,
        clientY: y,
        isPrimary: true,
        pointerId: 1,
        pointerType: "mouse",
      })
    );
  });

it("carries a widget over another and leaves the two in the new order", async () => {
  const layout = await home(...pages, work);
  const from = box(card("Weather"));
  const to = box(card("Checks"));
  const y = from.top + from.height / 2;
  const x = from.left + from.width / 2;
  await fire(card("Weather"), "pointerdown", x, y);
  for (let i = 1; i <= 10; i += 1) {
    await fire(window, "pointermove", x + ((to.left - from.left) * i) / 8, y);
    await frames(2);
  }
  // In hand it is under the pointer, and the other has made room.
  expect(box(card("Weather")).left).toBeGreaterThan(to.left);
  await frames(40);
  expect(box(card("Checks")).left).toBeCloseTo(from.left, 0);
  await fire(window, "pointerup", x + (to.left - from.left) * 1.25, y);
  await frames(80);
  expect(box(card("Weather")).left).toBeCloseTo(to.left, 0);
  expect(
    layout
      .state()
      .widgets.filter(({ kind }) => kind === "custom_ui")
      .map(({ id }) => id)
  ).toEqual(["Checks", "Weather"]);
});

const edit = async () => {
  await act(() =>
    userEvent.click(screen.getAllByTestId("home-space-dot")[0]!, { button: "right" })
  );
  await frames(20);
  const menu = within(screen.getByTestId("home-space-menu"));
  await act(async () => menu.getByText("Edit layout").click());
  await frames(60);
};
/** Takes the widget's corner and pulls it `x` and `y` further, still held. */
const pull = async (name: string, x: number, y: number) => {
  const grip = within(card(name)).getByRole("button", { name: "Size" });
  const { bottom, right } = box(card(name));
  await fire(grip, "pointerdown", right, bottom);
  await fire(window, "pointermove", right + x, bottom + y);
  await frames(40);
  return { x: right + x, y: bottom + y };
};

it("pulls a widget to medium, large, and back to small by its corner, the others making room before it is let go", async () => {
  const layout = await home(...pages);
  await edit();
  const sizes = () => layout.state().widgets.map(({ id, size }) => `${id} ${size}`);
  const saved = sizes();
  const cell = box(card("Weather")).width;
  const top = box(card("Checks")).top;

  // Short of half way it is as large as it is pulled, and takes no other size.
  let at = await pull("Weather", 40, 30);
  expect(box(card("Weather")).width).toBeCloseTo(cell + 40, 0);
  expect(box(card("Weather")).height).toBeCloseTo(cell + 30, 0);
  expect(screen.getByText("Weather small")).toBeVisible();
  // Past half way across (without pulling down) turns into medium.
  await fire(window, "pointermove", at.x + 80, at.y);
  await frames(40);
  expect(screen.getByText("Weather medium")).toBeVisible();
  expect(box(card("Checks")).top).toBeGreaterThan(top + 100);
  expect(sizes()).toEqual(saved);
  await fire(window, "pointerup", at.x + 80, at.y);
  await frames(60);
  expect(box(card("Weather")).width).toBeCloseTo(cell * 2 + 12, 0);
  expect(sizes()).toContain("Weather medium");

  // Pulling down from medium turns into large.
  at = await pull("Weather", 0, cell);
  expect(screen.getByText("Weather large")).toBeVisible();
  await fire(window, "pointerup", at.x, at.y);
  await frames(60);
  expect(sizes()).toContain("Weather large");

  // Pulling left from large turns back to small.
  at = await pull("Weather", -cell, 0);
  expect(screen.getByText("Weather small")).toBeVisible();
  await fire(window, "pointerup", at.x, at.y);
  await frames(60);
  expect(box(card("Weather")).width).toBeCloseTo(cell, 0);
  expect(box(card("Checks")).top).toBeCloseTo(top, 0);
  expect(sizes()).toContain("Weather small");
});

it("pulls the widget at the far side towards the near one, and Escape puts all back and goes on editing", async () => {
  const layout = await home(...pages);
  await edit();
  const before = layout.state().widgets;
  const was = box(card("Checks"));
  const other = box(card("Weather"));
  await pull("Checks", 100, 0);
  expect(box(card("Checks")).right).toBeCloseTo(was.right, 0);
  expect(box(card("Checks")).width).toBeCloseTo(was.width + 100, 0);
  expect(box(card("Weather")).top).toBeGreaterThan(other.top);
  await act(() => userEvent.keyboard("{Escape}"));
  await frames(60);
  expect(box(card("Checks"))).toEqual(was);
  expect(box(card("Weather"))).toEqual(other);
  expect(screen.getByText("Checks small")).toBeVisible();
  expect(layout.state().widgets).toEqual(before);
  expect(screen.getByTestId("home-space-edit-done")).toBeVisible();
});

it("leaves a widget's whole corner to be taken where the sidebar's edge lies over it", async () => {
  await home(...pages);
  const grip = within(card("Weather")).getByTestId("home-widget-grip");
  const { bottom, right } = box(card("Weather"));
  const seam = document.createElement("button");
  seam.dataset.railSeam = "";
  seam.style.cssText = `position:fixed;z-index:9;top:0;bottom:0;width:12px;left:${right - 4}px`;
  document.body.append(seam);
  try {
    const beside = () => document.elementFromPoint(right - 2, bottom - 3);
    expect(beside()).toBe(seam);
    await act(() => userEvent.hover(card("Weather")));
    expect(beside()).toBe(grip);
    expect(document.elementFromPoint(right - 2, bottom - 60)).toBe(seam);
    await act(() => userEvent.unhover(card("Weather")));
    expect(beside()).toBe(seam);
  } finally {
    seam.remove();
  }
});

it("resizes a widget by the corner that comes with the pointer, with the layout not edited", async () => {
  const layout = await home(...pages);
  const grip = within(card("Weather")).getByTestId("home-widget-grip");
  await act(() => userEvent.hover(screen.getByTestId("fp-greeting-column")));
  const { bottom: foot, right: end } = box(card("Weather"));
  expect(document.elementFromPoint(end - 3, foot - 3)).not.toBe(grip);
  await act(() => userEvent.hover(card("Weather")));
  const { bottom, right } = box(card("Weather"));
  expect(document.elementFromPoint(right - 3, bottom - 3)).toBe(grip);
  const at = await pull("Weather", box(card("Weather")).width, 0);
  await fire(window, "pointerup", at.x, at.y);
  await frames(60);
  expect(layout.state().widgets).toContainEqual(
    expect.objectContaining({ id: "Weather", size: "medium" })
  );
  expect(screen.queryByTestId("home-space-edit-done")).toBeNull();
});

it("makes the room a long page will take while its widget is still pulled, and lands there", async () => {
  await home(...pages, { type: "widget.add", widget: kept("Long") });
  await edit();
  const cell = box(card("Long")).width;
  const at = await pull("Long", cell * 0.8, cell);
  const made = box(card("Checks")).top;
  expect(made).toBeGreaterThan(box(card("Long")).top + 230);
  await fire(window, "pointerup", at.x, at.y);
  await frames(60);
  expect(box(card("Long")).bottom + 12).toBeCloseTo(made, 0);
  expect(box(card("Checks")).top).toBeCloseTo(made, 0);
});

it("turns a widget's size from the keyboard at its corner", async () => {
  await home(...pages);
  await edit();
  const grip = within(card("Weather")).getByRole("button", { name: "Size" });
  grip.focus();
  await act(() => userEvent.keyboard("{Enter}"));
  await frames(60);
  expect(screen.getByText("Weather medium")).toBeVisible();
  await act(() => userEvent.keyboard("{Enter}"));
  await frames(60);
  expect(screen.getByText("Weather large")).toBeVisible();
});

it("holds the place of a page being made, and shows the page in it", async () => {
  const layout = await home(...pages);
  await act(async () =>
    layout.dispatch({
      type: "widget.add",
      widget: {
        id: "Rates",
        spaceId: homeDefaultSpaceId,
        kind: "custom_ui",
        size: "small",
        kept: true,
        asked: { text: "Rates", sent: "Rates", at: 1, request: "request-1" },
      },
    })
  );
  await frames(60);
  const place = box(card("Rates"));
  expect(card("Rates")).toHaveAttribute("aria-busy", "true");
  expect(within(card("Rates")).getByTestId("home-widget-skeleton")).toBeVisible();

  await act(async () =>
    layout.dispatch({ type: "widget.made", id: "Rates", ui: kept("Rates").ui! })
  );
  await frames(60);
  expect(screen.getByText("Rates small")).toBeVisible();
  expect(within(card("Rates")).queryByTestId("home-widget-skeleton")).toBeNull();
  expect(box(card("Rates"))).toMatchObject({ left: place.left, top: place.top });

  // Another size of what is there already is not a wait.
  await act(() => userEvent.click(card("Rates"), { button: "right" }));
  await frames(2);
  const menu = screen.getByTestId("home-widget-menu");
  await act(() => userEvent.click(within(menu).getByText("Large", { exact: true })));
  expect(screen.getByText("Rates large")).toBeVisible();
  expect(within(card("Rates")).queryByTestId("home-widget-skeleton")).toBeNull();
});

it("leaves another Space's right click where the reader is, until they choose there", async () => {
  const layout = await home(...pages, work);
  const [, dot] = screen.getAllByTestId("home-space-dot");
  await act(() => userEvent.click(dot!, { button: "right" }));
  await frames(60);
  expect(screen.getByTestId("home-space-menu")).toBeVisible();
  expect(layout.state().activeSpaceId).toBe(homeDefaultSpaceId);
  await press("Rename", "menuitem");
  await frames(60);
  expect(layout.state().activeSpaceId).toBe("work");
  // No longer than it is kept.
  const name = screen.getByTestId("home-space-rename");
  await act(() => userEvent.fill(name, ""));
  await act(() => userEvent.keyboard("W".repeat(homeSpaceNameLimit + 5)));
  expect((name as HTMLInputElement).value).toHaveLength(homeSpaceNameLimit);
});

const removals = (layout: HomeLayoutAdapter) => {
  const told = vi.spyOn(layout, "dispatch");
  return () => told.mock.calls.filter(([{ type }]) => type === "widget.remove").length;
};
const startRemoving = async (widget: string) => {
  await act(() => userEvent.click(card(widget), { button: "right" }));
  await frames(2);
  const menu = screen.getByTestId("home-widget-menu");
  await act(async () => within(menu).getByText("Remove", { exact: true }).click());
};

it("takes a widget off once, however often it is asked to while it fades", async () => {
  const layout = await home(...pages);
  const count = removals(layout);
  await startRemoving("Weather");
  await startRemoving("Weather");
  await frames(60);
  expect(count()).toBe(1);
  await noticed();
  expect(screen.getAllByRole("button", { name: "Undo" })).toHaveLength(1);
});

it("has taken a widget off when Home goes while it fades, and does nothing after", async () => {
  const layout = await home(...pages);
  const count = removals(layout);
  await startRemoving("Weather");
  cleanup();
  expect(count()).toBe(1);
  await frames(60);
  expect(count()).toBe(1);
});

it("lets the controls on a card that opens keep their own press", async () => {
  await home({ type: "widget.add", widget: { ...kept("Form"), size: "large" } });
  const controls = within(card("Form"));
  for (const control of [
    controls.getByText("Agree"),
    controls.getByRole("checkbox"),
    controls.getByRole("combobox"),
    controls.getByRole("textbox"),
    controls.getByRole("tab"),
    controls.getByRole("switch"),
  ]) {
    const at = box(control);
    expect(
      document.elementFromPoint(at.left + at.width / 2, at.top + at.height / 2)
    ).toBe(control);
  }
});

it.each([
  ["moves", undefined],
  ["stands", "true"],
])("a widget that comes %s at once", async (_, less) => {
  if (less) document.documentElement.dataset.commaReducedMotion = less;
  const layout = await home(...pages);
  await act(async () =>
    layout.dispatch({
      type: "widget.add",
      widget: {
        id: "Rates",
        spaceId: homeDefaultSpaceId,
        kind: "custom_ui",
        size: "small",
        kept: true,
        asked: { text: "Rates", sent: "Rates", at: 1, request: "request-1" },
      },
    })
  );
  const lift = card("Rates").firstElementChild!;
  expect(getComputedStyle(lift).animationName === "none").toBe(less === "true");
});

/** The ground under the left side, as it is drawn. */
const ground = () =>
  getComputedStyle(screen.getByTestId("fp-greeting-column").parentElement!)
    .getPropertyValue("--comma-chrome-bg")
    .trim();

it("gives a new Space the theme picked for it, and says which", async () => {
  const layout = await home(...pages);
  await openCreate();
  await frames(60);
  const field = screen.getByTestId("home-space-theme");
  expect(field).toHaveTextContent("Plain");
  await act(() => userEvent.click(field));
  await frames(20);
  const picker = screen.getByRole("dialog", { name: "Space theme" });
  // Beside the left side, never over it.
  expect(box(picker).left).toBeGreaterThanOrEqual(box(side()).right);
  await act(() =>
    userEvent.click(within(picker).getByRole("button", { name: "Mist" }))
  );
  await frames(20);
  expect(field).toHaveTextContent("Mist");
  // A color of one's own has no preset's name.
  await act(async () =>
    within(picker).getByRole("slider", { name: "Color 1" }).focus()
  );
  await act(() => userEvent.keyboard("{ArrowUp}{ArrowUp}{ArrowUp}"));
  await frames(20);
  expect(field).toHaveTextContent("Custom");
  await act(() => userEvent.fill(screen.getByTestId("home-space-name"), "Trip"));
  await press("Create Space");
  await frames(80);
  const { theme } = layout.state().spaces.find(({ name }) => name === "Trip")!;
  expect(theme!.points).toHaveLength(1);
  for (const { x, y } of theme!.points) {
    // The wheel's own square: 0 to 1, its middle at a half.
    expect(Math.hypot(x - 0.5, y - 0.5)).toBeLessThanOrEqual(0.5);
    expect(x).toBeGreaterThanOrEqual(0);
  }
});

it("paints a color as it is dragged, and keeps it when it is let go", async () => {
  const layout = await home(...pages, {
    type: "space.update",
    id: homeDefaultSpaceId,
    theme: { mode: "light", points: [{ x: 0.8, y: 0.5 }], intensity: 0.8, grain: 0 },
  });
  await act(() =>
    userEvent.click(screen.getByTestId("home-space-dot"), { button: "right" })
  );
  await frames(2);
  await press("Space theme…", "menuitem");
  await frames(20);
  const color = screen.getByRole("slider", { name: "Color 1" });
  const { left: x, top: y } = box(color);
  const before = ground();
  await fire(color, "pointerdown", x + 6, y + 6);
  await fire(window, "pointermove", x - 90, y + 20);
  await frames(2);
  const during = ground();
  expect(during).not.toBe(before);
  expect(layout.state().spaces[0]!.theme!.points).toEqual([{ x: 0.8, y: 0.5 }]);
  await fire(window, "pointerup", x - 90, y + 20);
  await frames(60);
  expect(ground()).toBe(during);
  expect(layout.state().spaces[0]!.theme!.points).not.toEqual([{ x: 0.8, y: 0.5 }]);
});

it("places the 1x1 New widget card at the grid tail, hides it in edit mode, and opens new-widget flow on click", async () => {
  await act(async () => writeWidgetFocus("test", undefined));
  let observedFocus: WidgetFocus | undefined;
  function FocusSpy() {
    observedFocus = useWidgetFocus("test");
    return null;
  }
  const spy = render(<FocusSpy />);
  const layout = await home();
  const add = screen.getByTestId("home-widget-new");
  const addItem = add.closest("li")!;
  expect(add).toBeVisible();
  expect(add).toHaveTextContent("New widget");
  expect(addItem).not.toHaveAttribute("data-widget-id");
  // Empty Space: cell (0, 0) at 1x1 size
  const emptyRect = box(add);
  expect(emptyRect.width).toBeCloseTo(152, 0);
  expect(emptyRect.height).toBeCloseTo(152, 0);

  // Clicking opens the new-widget composer focus
  await act(() => userEvent.click(add));
  expect(observedFocus).toEqual({ kind: "new" });
  spy.unmount();
  await act(async () => writeWidgetFocus("test", undefined));

  // Add 1 regular widget -> New widget moves to right column of row 0
  await act(async () =>
    layout.dispatch({ type: "widget.add", widget: kept("Weather") })
  );
  await frames(60);
  expect(box(add).top).toBeCloseTo(box(card("Weather")).top, 1);
  expect(box(add).left).toBeGreaterThan(box(card("Weather")).right);

  // Add 2nd regular widget -> New widget moves to row 1 left
  await act(async () =>
    layout.dispatch({ type: "widget.add", widget: kept("Checks") })
  );
  await frames(60);
  expect(box(add).top).toBeGreaterThan(box(card("Weather")).bottom);
  expect(box(add).left).toBeCloseTo(box(card("Checks")).left, 1);

  // Edit mode hides the New widget card cleanly and makes it non-interactive
  await act(() =>
    userEvent.click(screen.getByTestId("home-space-dot"), { button: "right" })
  );
  await frames(10);
  await act(() => screen.getByText("Edit layout").click());
  await frames(20);
  expect(addItem).toHaveAttribute("data-hidden");
  expect(getComputedStyle(addItem).pointerEvents).toBe("none");
  await act(() => userEvent.click(screen.getByTestId("home-space-edit-done")));
  await frames(20);
  expect(addItem).not.toHaveAttribute("data-hidden");
});

const wornBy = (name: string) =>
  getComputedStyle(screen.getByText(name).closest(".comma-chrome")!)
    .getPropertyValue("--comma-chrome-bg")
    .trim();

it("leaves the Space under the form in its own colors when no new one is made", async () => {
  await home(...pages, {
    type: "space.update",
    id: homeDefaultSpaceId,
    theme: { mode: "light", points: [{ x: 0.8, y: 0.5 }], intensity: 0.8, grain: 0 },
  });
  const before = wornBy("Weather small");
  await openCreate();
  await frames(60);
  await act(() => userEvent.click(screen.getByTestId("home-space-theme")));
  await frames(20);
  await act(() => userEvent.click(screen.getByRole("button", { name: "Mist" })));
  await frames(20);
  const color = screen.getByRole("slider", { name: "Color 1" });
  const { left: x, top: y } = box(color);
  await fire(color, "pointerdown", x + 6, y + 6);
  await fire(window, "pointermove", x + 40, y + 40);
  await frames(2);
  await fire(window, "pointerup", x + 40, y + 40);
  await frames(60);
  for (let i = 0; i < 3 && screen.queryByTestId("home-pane-create"); i += 1) {
    await act(() => userEvent.keyboard("{Escape}"));
    await frames(80);
    (document.activeElement as HTMLElement | null)?.blur();
  }
  expect(screen.queryByTestId("home-pane-create")).toBeNull();
  expect(wornBy("Weather small")).toBe(before);
});

it("wears the plain look until a theme is chosen, whatever scheme the app is in", async () => {
  const layout = createMemoryHomeLayout(emptyHomeLayout);
  for (const action of pages) layout.dispatch(action);
  const inScheme = (colorScheme: "light" | "dark") => (
    <StaticCommaClientSettingsProvider settings={defaultCommaClientSettings}>
      <CommaAppearanceProvider colorScheme={colorScheme}>
        <Home layout={layout} />
      </CommaAppearanceProvider>
    </StaticCommaClientSettingsProvider>
  );
  const view = render(inScheme("light"));
  await frames(60);
  const unset = wornBy("Weather small");
  view.rerender(inScheme("dark"));
  await frames(2);
  expect(document.documentElement.dataset.theme).toBe("Dark mode");
  expect(wornBy("Weather small")).toBe(unset);
  // Chosen, it is the same look.
  await act(async () =>
    layout.dispatch({
      type: "space.update",
      id: homeDefaultSpaceId,
      theme: plainSpaceTheme,
    })
  );
  await frames(2);
  expect(wornBy("Weather small")).toBe(unset);
});

it("has the introduction step aside while a Space is made where it lies", async () => {
  // As tall as the left side, whose bar is at the window's foot.
  await page.viewport(900, 700);
  render(
    <StaticCommaClientSettingsProvider settings={defaultCommaClientSettings}>
      <Home layout={createMemoryHomeLayout(emptyHomeLayout)} />
      <CommaI18nProvider locale="en">
        <WebIntroCard userId="u" />
      </CommaI18nProvider>
    </StaticCommaClientSettingsProvider>
  );
  await frames(60);
  const intro = screen.getByTestId("web-intro-card");
  const isThere = () => {
    for (const animation of intro.getAnimations()) animation.finish();
    return !intro.inert && Number(getComputedStyle(intro).opacity) === 1;
  };
  expect(isThere()).toBe(true);
  await openCreate();
  await frames(60);
  isThere();
  expect(intro.inert).toBe(true);
  expect(Number(getComputedStyle(intro).opacity)).toBe(0);
  const create = box(screen.getByRole("button", { name: "Create Space" }));
  expect(
    screen
      .getByTestId("home-pane-create")
      .contains(
        document.elementFromPoint(
          create.left + create.width / 2,
          create.top + create.height / 2
        )
      )
  ).toBe(true);
  await act(() => userEvent.keyboard("{Escape}"));
  await frames(80);
  expect(isThere()).toBe(true);
});

it("stands the bar 5px under the middle of the footer row so space icons optically bottom-align with the 24px rail avatar", async () => {
  await home(work);
  const middle = (node: Element) => box(node).top + box(node).height / 2;
  const footer = box(side()).bottom - 34 / 2;
  expect(middle(screen.getByTestId("home-space-add"))).toBeCloseTo(footer + 5, 1);
  for (const dot of screen.getAllByTestId("home-space-dot")) {
    expect(middle(dot)).toBeCloseTo(footer + 5, 1);
    expect(middle(dot) + 14 / 2).toBeCloseTo(footer + 24 / 2, 1);
  }
  await openCreate();
  await frames(60);
  expect(box(screen.getByTestId("home-pane-create")).bottom).toBeCloseTo(
    box(screen.getByTestId("home-space-bar")).top,
    1
  );
});

for (const n of [7, 20, 24]) {
  it(`keeps all space dots and add button reachable inside the 332px sidebar at ${n} spaces`, async () => {
    const layout = await home(
      ...Array.from({ length: n - 1 }, (_, i) => ({
        type: "space.create" as const,
        id: `s${i}`,
        name: `space ${i}`,
      }))
    );
    const dots = screen.getAllByTestId("home-space-dot");
    expect(dots).toHaveLength(n);
    const end = box(side()).right;
    const add = screen.getByTestId("home-space-add");
    const assess = () => {
      const collisions = dots
        .filter(
          (d) =>
            box(d).right > box(add).left ||
            box(d).left < box(side()).left ||
            !d.contains(
              document.elementFromPoint(box(d).left + box(d).width / 2, box(d).top + 14)
            )
        )
        .map((d) => d.ariaLabel);
      expect(collisions).toEqual([]);
      expect(box(add).right).toBeLessThanOrEqual(end);
    };
    assess();
    await act(() =>
      layout.dispatch({ type: "space.activate", id: `s${Math.floor(n / 2)}` })
    );
    await frames(60);
    assess();
  });
}

it("enters edit mode cleanly with 64 widgets", async () => {
  await home(
    ...Array.from({ length: 64 }, (_, i) => ({
      type: "widget.add" as const,
      widget: kept(`card${i}`),
    }))
  );
  await act(() =>
    userEvent.click(screen.getByTestId("home-space-dot"), { button: "right" })
  );
  await frames(20);
  await act(() => screen.getByText("Edit layout").click());
  await frames(60);
  expect(screen.getByTestId("home-space-edit-done")).toBeVisible();
  expect(screen.getAllByRole("button", { name: /Remove card/ })).toHaveLength(64);
});

it("drags a Large card by its right half cleanly past a lone Regular card and another Large card", async () => {
  const layout = await home(
    { type: "widget.add", widget: { ...kept("Briefing"), size: "large" } },
    { type: "widget.add", widget: kept("Meetings") },
    { type: "widget.add", widget: { ...kept("PRs"), size: "large" } }
  );
  const order = () =>
    layout
      .state()
      .widgets.filter(({ kind }) => kind === "custom_ui")
      .map(({ id }) => id);
  expect(order()).toEqual(["PRs", "Meetings", "Briefing"]);

  // 1) Grab PRs on its right half (80% across) and drag down below lone Regular Meetings.
  const pr0 = box(card("PRs"));
  const gx0 = pr0.left + pr0.width * 0.8;
  const gy0 = pr0.top + 32;
  await fire(card("PRs"), "pointerdown", gx0, gy0);
  for (let i = 1; i <= 10; i += 1) {
    await fire(window, "pointermove", gx0, gy0 + (120 * i) / 10);
    await frames(2);
  }
  await fire(window, "pointerup", gx0, gy0 + 120);
  await frames(80);
  expect(order()).toEqual(["Meetings", "PRs", "Briefing"]);

  // 2) Drag PRs from middle to bottom past Briefing.
  const pr1 = box(card("PRs"));
  const gx1 = pr1.left + pr1.width * 0.8;
  const gy1 = pr1.top + 32;
  await fire(card("PRs"), "pointerdown", gx1, gy1);
  for (let i = 1; i <= 10; i += 1) {
    await fire(window, "pointermove", gx1, gy1 + (210 * i) / 10);
    await frames(2);
  }
  await fire(window, "pointerup", gx1, gy1 + 210);
  await frames(80);
  expect(order()).toEqual(["Meetings", "Briefing", "PRs"]);

  // 3) Drag PRs by its right half back to top above Meetings.
  const pr2 = box(card("PRs"));
  const travel = pr2.top - box(card("Meetings")).top;
  const gx2 = pr2.left + pr2.width * 0.8;
  const gy2 = pr2.top + 32;
  await fire(card("PRs"), "pointerdown", gx2, gy2);
  for (let i = 1; i <= 16; i += 1) {
    await fire(window, "pointermove", gx2, gy2 - (travel * i) / 16);
    await frames(2);
  }
  await fire(window, "pointerup", gx2, gy2 - travel);
  await frames(80);
  expect(order()).toEqual(["PRs", "Meetings", "Briefing"]);
});

it("sets data-menu-open for iOS card lift, keeps spotlight edge pointer-events-none, and keeps ... stable on hover and menu close", async () => {
  await home(...pages);
  const checks = card("Checks");
  const more = within(checks).getByTestId("home-widget-actions");

  // Hover card -> ... button visible
  await act(() => userEvent.hover(checks));
  await frames(10);
  expect(getComputedStyle(more).pointerEvents).toBe("auto");

  // Right-click opens menu -> data-menu-open="true" set, menu visible & anchored beside card,
  // and spotlight edge never intercepts hit-testing on the card's ... button
  await act(() => userEvent.click(checks, { button: "right" }));
  await frames(4);
  expect(checks).toHaveAttribute("data-menu-open", "true");
  const menu = screen.getByTestId("home-widget-menu");
  expect(menu).toBeVisible();
  const cardRect = checks.getBoundingClientRect();
  const menuRect = menu.getBoundingClientRect();
  expect(
    menuRect.top >= cardRect.bottom - 2 || menuRect.bottom <= cardRect.top + 2
  ).toBe(true);
  expect(screen.getByTestId("home-widget-spotlight")).toBeVisible();

  // Close menu with Escape -> data-menu-open cleared and ... button remains hit-testable inside card
  await act(() => userEvent.keyboard("{Escape}"));
  await frames(15);
  expect(checks).not.toHaveAttribute("data-menu-open");
  const moreRect = more.getBoundingClientRect();
  const hitAtMore = document.elementFromPoint(
    moreRect.left + moreRect.width / 2,
    moreRect.top + moreRect.height / 2
  );
  expect(hitAtMore).not.toBeNull();
  expect(checks.contains(hitAtMore)).toBe(true);
});

function waitGridTransition(el: HTMLElement) {
  return new Promise<void>((resolve) => {
    const onEnd = (e: TransitionEvent) => {
      if (e.target !== el || e.propertyName !== "grid-template-rows") return;
      el.removeEventListener("transitionend", onEnd);
      resolve();
    };
    el.addEventListener("transitionend", onEnd);
  });
}

it("keeps ChatTaskPanel popover visible and hit-testable when open, and collapses to 0fr when veiled (R3 P0-2)", async () => {
  await page.viewport(1024, 720);
  const ws = "ws_docks_r3";
  const userId = "u-docks";
  const scope = {
    conversationId: "home",
    enabled: true,
    home: true,
    taskConversationId: undefined,
    workspaceId: ws,
  };
  const focusKey = homeLayoutKey(ws, userId);
  const tasks = [
    {
      conversationId: "loop-1",
      groupId: "grp-1",
      createdAt: "2026-12-29T00:00:00.000Z",
      isLoop: true,
      loopCadence: "Every morning",
      statusBucket: "in_progress" as const,
      title: "Morning digest",
    },
    {
      conversationId: "loop-2",
      groupId: "grp-1",
      createdAt: "2026-12-29T00:01:00.000Z",
      isLoop: true,
      loopCadence: "Every evening",
      statusBucket: "in_progress" as const,
      title: "Evening wrap",
    },
  ];

  writeWidgetFocus(focusKey, undefined);

  const initialLayout: HomeLayoutValue = {
    workspace: ws,
    loaded: true,
    spaces: [],
    widgets: [],
    dismissedBuiltinTypes: [],
    dismissedLoopConversationIds: [],
    activeSpaceId: null,
    revision: 1,
    failure: null,
  };
  const coreClient = {
    call: vi.fn((_name: string, _params: unknown) => Promise.resolve(null)),
    subscribe: vi.fn((_topic: unknown, next: (v: unknown) => void) => {
      next(initialLayout);
      return () => {};
    }),
  } as unknown as CoreClient;

  const { container } = render(
    <CommaI18nProvider locale="en">
      <HomeSpacesScope enabled>
        <CoreProvider client={coreClient}>
          <CommaAuthContext.Provider value={{ userId } as never}>
            <div
              style={{
                position: "fixed",
                bottom: 24,
                left: 120,
                width: 560,
              }}
            >
              <ComposerDocks widgetMode={scope}>
                <ChatTaskPanel
                  items={tasks as never}
                  onArchive={vi.fn()}
                  onReveal={vi.fn()}
                  onDismiss={vi.fn()}
                  onOpen={vi.fn()}
                />
              </ComposerDocks>
            </div>
          </CommaAuthContext.Provider>
        </CoreProvider>
      </HomeSpacesScope>
    </CommaI18nProvider>
  );

  await frames(4);
  const docks = container.querySelector(".comma-chat-composer-docks") as HTMLElement;
  const inner = container.querySelector(
    ".comma-chat-composer-docks-inner"
  ) as HTMLElement;
  expect(docks).not.toBeNull();
  expect(docks).not.toHaveAttribute("data-veiled");
  expect(docks).not.toHaveAttribute("data-clipped");
  expect(getComputedStyle(inner).overflowY).toBe("visible");

  // Click toggle in steady open state -> popover must NOT be clipped and must be hit-testable
  const toggle = screen.getByTestId("chat-task-panel-toggle");
  await act(() => userEvent.click(toggle));
  await frames(6);

  const popover = container.querySelector(".comma-chat-dock-popover") as HTMLElement;
  expect(popover).not.toBeNull();
  expect(popover).toBeVisible();
  const popRect = popover.getBoundingClientRect();
  const toggleRect = toggle.getBoundingClientRect();
  expect(popRect.height).toBeGreaterThan(40);
  expect(popRect.bottom).toBeLessThanOrEqual(toggleRect.top + 8);
  const hit = document.elementFromPoint(
    popRect.left + popRect.width / 2,
    popRect.top + Math.min(24, popRect.height / 2)
  );
  expect(hit).not.toBeNull();
  expect(popover.contains(hit)).toBe(true);

  // Enter New widget mode -> veiled + clipped + collapses to 0px
  const collapsed = waitGridTransition(docks);
  await act(() => {
    writeWidgetFocus(focusKey, { kind: "new" });
  });
  await collapsed;
  await frames(2);
  expect(docks).toHaveAttribute("data-veiled", "true");
  expect(docks).toHaveAttribute("data-clipped", "true");
  expect(getComputedStyle(inner).overflowY).toBe("hidden");
  expect(docks.getBoundingClientRect().height).toBeLessThanOrEqual(1);

  // Exit New widget mode -> restores visible overflow after transition and popover remains hit-testable
  const expanded = waitGridTransition(docks);
  await act(() => {
    writeWidgetFocus(focusKey, undefined);
  });
  await expanded;
  await frames(2);
  expect(docks).not.toHaveAttribute("data-veiled");
  expect(docks).not.toHaveAttribute("data-clipped");
  expect(getComputedStyle(inner).overflowY).toBe("visible");

  await act(() => userEvent.click(screen.getByTestId("chat-task-panel-toggle")));
  await frames(6);
  const popoverAfter = container.querySelector(
    ".comma-chat-dock-popover"
  ) as HTMLElement;
  expect(popoverAfter).not.toBeNull();
  const afterRect = popoverAfter.getBoundingClientRect();
  expect(afterRect.height).toBeGreaterThan(40);
  const hitAfter = document.elementFromPoint(
    afterRect.left + afterRect.width / 2,
    afterRect.top + Math.min(24, afterRect.height / 2)
  );
  expect(hitAfter).not.toBeNull();
  expect(popoverAfter.contains(hitAfter)).toBe(true);

  writeWidgetFocus(focusKey, undefined);
});

function responsiveWidgetBody(widget: HomeWidgetRecord, rich: boolean) {
  if (widget.id === "Gmail") {
    return rich ? (
      <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
        {Array.from({ length: 5 }, (_, i) => (
          <div key={i} style={{ height: 36 }}>
            {`Inbox item ${i + 1}`}
          </div>
        ))}
      </div>
    ) : (
      <div style={{ display: "flex", flexDirection: "column", gap: 6 }}>
        <p style={{ margin: 0, lineHeight: "18px" }}>
          Refresh to check unread messages.
        </p>
        <button type="button" style={{ height: 28 }}>
          Update now
        </button>
      </div>
    );
  }
  if (widget.id === "Overflow") {
    return (
      <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
        {Array.from({ length: 14 }, (_, i) => (
          <div key={i} style={{ height: 36 }}>
            {`Row ${i + 1}`}
          </div>
        ))}
      </div>
    );
  }
  if (widget.id === "Metric") {
    return (
      <div
        style={{
          display: "flex",
          minHeight: 88,
          alignItems: "stretch",
          gap: 12,
        }}
      >
        <div style={{ width: "45%" }}>98.4%</div>
        <div data-testid="metric-sparkline" style={{ flex: 1, minHeight: 88 }} />
      </div>
    );
  }
  return <p style={{ margin: 0 }}>{widget.id}</p>;
}

it("sizes responsive Medium/Large cards to natural bounded height, caps Small at 176px on wide rails, and keeps Edit layout clear of titles", async () => {
  const base = createMemoryHomeLayout(emptyHomeLayout);
  const actions: HomeLayoutAction[] = [
    { type: "widget.add", widget: { ...kept("Gmail"), size: "large" } },
    { type: "widget.add", widget: { ...kept("Overflow"), size: "large" } },
    { type: "widget.add", widget: { ...kept("Metric"), size: "medium" } },
    { type: "widget.add", widget: { ...kept("Alpha"), size: "small" } },
    { type: "widget.add", widget: { ...kept("Beta"), size: "small" } },
  ];
  for (const action of actions) base.dispatch(action);
  base.dispatch({ type: "space.activate", id: homeDefaultSpaceId });

  function Harness({ railWidth, rich }: { railWidth: number; rich: boolean }) {
    return (
      <CommaI18nProvider locale="en">
        <SpaceChromeFrame>
          <SpaceChrome
            style={{
              boxSizing: "border-box",
              display: "flex",
              height: 900,
              paddingInline: `${inset.start}px ${inset.end}px`,
              width: railWidth,
            }}
          >
            <HomeSpaces
              active
              date="Tuesday, December 8"
              decide={{
                label: "2 to decide",
                title: "To decide",
                open: false,
                view: null,
                onOpen: () => {},
                onClose: () => {},
              }}
              draftKey="responsive-geo"
              greeting="Good morning"
              layout={base}
              loops={[]}
              onAsk={asked}
              strip={null}
              viewOf={(widget) => ({
                title: widget.title ?? widget.id,
                making: false,
                updatedAt: clock.now(),
                renderBody: () => responsiveWidgetBody(widget, rich),
              })}
            />
          </SpaceChrome>
        </SpaceChromeFrame>
        <Toaster />
      </CommaI18nProvider>
    );
  }

  const { rerender } = render(<Harness railWidth={width} rich={false} />);
  await frames(60);

  // 1. Sparse Large guide card stays compact (< 150px, >= 104px) with no dead whitespace.
  const sparseGmailH = box(card("Gmail")).height;
  expect(sparseGmailH).toBeGreaterThanOrEqual(103);
  expect(sparseGmailH).toBeLessThan(150);

  // 2. Overflowing Large card clamps at grid width (~316px at 332px rail) and clips cleanly.
  const overflowCard = card("Overflow");
  const overflowH = box(overflowCard).height;
  expect(overflowH).toBeGreaterThanOrEqual(280);
  expect(overflowH).toBeLessThanOrEqual(320);
  const overflowBody = overflowCard.querySelector(".comma-widget-body") as HTMLElement;
  expect(getComputedStyle(overflowBody).overflowY).toBe("clip");

  // 3. Medium metric + sparkline never collapses.
  const sparkRect = box(screen.getByTestId("metric-sparkline"));
  expect(sparkRect.height).toBeGreaterThanOrEqual(84);
  expect(box(card("Metric")).height).toBeGreaterThanOrEqual(104);

  // 4. Small 1x1 pair share identical height at standard width.
  expect(box(card("Alpha")).height).toBeCloseTo(box(card("Beta")).height, 0);

  // 5. Expanding sparse Gmail to 5 items grows the card naturally.
  rerender(<Harness railWidth={width} rich={true} />);
  await frames(60);
  const richGmailH = box(card("Gmail")).height;
  expect(richGmailH).toBeGreaterThan(sparseGmailH + 70);
  expect(richGmailH).toBeLessThanOrEqual(320);

  // 6. Widening the rail to 440px caps Small at 176px and Large at 380px.
  rerender(<Harness railWidth={440} rich={true} />);
  await frames(60);
  expect(box(card("Alpha")).height).toBeLessThanOrEqual(176.5);
  expect(box(card("Alpha")).height).toBeCloseTo(box(card("Beta")).height, 0);
  expect(box(card("Overflow")).height).toBeLessThanOrEqual(380.5);
  expect(box(card("Overflow")).height).toBeGreaterThanOrEqual(360);

  // 7. Edit layout corner grip on a compact Large card never overlaps its title.
  rerender(<Harness railWidth={width} rich={false} />);
  await frames(60);
  await act(() => userEvent.click(card("Gmail"), { button: "right" }));
  await frames(2);
  await act(() =>
    userEvent.click(screen.getByRole("menuitem", { name: "Edit layout" }))
  );
  await frames(20);
  const gmailCard = card("Gmail");
  const titleEl = within(gmailCard).getByText("Gmail");
  const gripEl = within(gmailCard).getByTestId("home-widget-grip");
  expect(box(gripEl).top).toBeGreaterThanOrEqual(box(titleEl).bottom - 1);
});

function anchorWidgetBody(widget: HomeWidgetRecord, expanded: boolean) {
  return widget.id === "Row 0" && expanded ? (
    <div style={{ height: 260 }}>Expanded row 0</div>
  ) : (
    <p style={{ margin: 0 }}>{widget.id}</p>
  );
}

it("scroll-anchors visible cards and trailing New widget button across mid-scroll and bottom-scroll grow/shrink", async () => {
  const base = createMemoryHomeLayout(emptyHomeLayout);
  // Reverse-insert so Row 0 stands at the very top of the grid (homeLayoutModel prepends).
  for (let i = 7; i >= 0; i--) {
    base.dispatch({
      type: "widget.add",
      widget: { ...kept(`Row ${i}`), size: "large" },
    });
  }
  base.dispatch({ type: "space.activate", id: homeDefaultSpaceId });

  function AnchorHarness({ expanded }: { expanded: boolean }) {
    return (
      <CommaI18nProvider locale="en">
        <SpaceChromeFrame>
          <SpaceChrome
            style={{
              boxSizing: "border-box",
              display: "flex",
              height: 520,
              paddingInline: `${inset.start}px ${inset.end}px`,
              width,
            }}
          >
            <HomeSpaces
              active
              date="Tuesday, December 8"
              decide={{
                label: "2 to decide",
                title: "To decide",
                open: false,
                view: null,
                onOpen: () => {},
                onClose: () => {},
              }}
              draftKey="anchor-geo"
              greeting="Good morning"
              layout={base}
              loops={[]}
              onAsk={asked}
              strip={null}
              viewOf={(widget) => ({
                title: widget.title ?? widget.id,
                making: false,
                updatedAt: clock.now(),
                renderBody: () => anchorWidgetBody(widget, expanded),
              })}
            />
          </SpaceChrome>
        </SpaceChromeFrame>
        <Toaster />
      </CommaI18nProvider>
    );
  }

  const { rerender } = render(<AnchorHarness expanded={false} />);
  await frames(60);

  const scroller = card("Row 0").closest("[data-space-scroll]") as HTMLElement;
  const row0BeforeH = box(card("Row 0")).height;

  // 1. Mid-scroll: Row 0 is completely above viewport, Row 3 is visible.
  await act(async () => {
    scroller.scrollTop = 260;
  });
  await frames(4);
  expect(box(card("Row 0")).bottom).toBeLessThanOrEqual(box(scroller).top);
  expect(box(card("Row 3")).top).toBeGreaterThanOrEqual(box(scroller).top);
  const topBefore = box(card("Row 3")).top;

  rerender(<AnchorHarness expanded={true} />);
  await frames(6);
  expect(box(card("Row 0")).height).toBeGreaterThan(row0BeforeH + 100);
  const topMid = box(card("Row 3")).top;
  await frames(60);
  const topAfter = box(card("Row 3")).top;
  expect(Math.abs(topMid - topBefore)).toBeLessThan(1.5);
  expect(Math.abs(topAfter - topBefore)).toBeLessThan(1.5);

  // Shrink Row 0 back while mid-scrolled: Row 3 stays anchored.
  rerender(<AnchorHarness expanded={false} />);
  await frames(6);
  const topShrinkMid = box(card("Row 3")).top;
  await frames(60);
  const topShrinkAfter = box(card("Row 3")).top;
  expect(Math.abs(topShrinkMid - topBefore)).toBeLessThan(1.5);
  expect(Math.abs(topShrinkAfter - topBefore)).toBeLessThan(1.5);

  // 2. Bottom-scroll (pinned at max scrollTop): growing Row 0 must expand DOM height BEFORE
  // updating scrollTop so scrollTop is never clamped, and both Row 7 and trailing "+ New widget" stay locked.
  await act(async () => {
    scroller.scrollTop = scroller.scrollHeight - scroller.clientHeight;
  });
  await frames(4);
  const row7BottomBefore = box(card("Row 7")).top;
  const newBtn = screen.getByRole("button", { name: /new widget/i });
  const newBtnBefore = box(newBtn).top;

  rerender(<AnchorHarness expanded={true} />);
  await frames(6);
  const row7GrowMid = box(card("Row 7")).top;
  const newBtnGrowMid = box(newBtn).top;
  await frames(60);
  const row7GrowAfter = box(card("Row 7")).top;
  const newBtnGrowAfter = box(newBtn).top;

  expect(Math.abs(row7GrowMid - row7BottomBefore)).toBeLessThan(1.5);
  expect(Math.abs(row7GrowAfter - row7BottomBefore)).toBeLessThan(1.5);
  expect(Math.abs(newBtnGrowMid - newBtnBefore)).toBeLessThan(1.5);
  expect(Math.abs(newBtnGrowAfter - newBtnBefore)).toBeLessThan(1.5);
});

function crossSpaceBody(widget: HomeWidgetRecord) {
  return widget.id === "TallSource" ? (
    <div style={{ height: 270 }}>Tall carried card</div>
  ) : (
    <p style={{ margin: 0 }}>{widget.id}</p>
  );
}

it("preserves carried Large card height and existing cards when dragging into an unmounted non-empty Space", async () => {
  const base = createMemoryHomeLayout(emptyHomeLayout);
  base.dispatch({
    type: "widget.add",
    widget: { ...kept("TallSource"), size: "large" },
  });
  base.dispatch(work);
  base.dispatch({
    type: "widget.add",
    widget: { ...kept("WorkExisting", "work"), size: "small" },
  });
  base.dispatch({ type: "space.activate", id: homeDefaultSpaceId });

  render(
    <CommaI18nProvider locale="en">
      <SpaceChromeFrame>
        <SpaceChrome
          style={{
            boxSizing: "border-box",
            display: "flex",
            height: 700,
            paddingInline: `${inset.start}px ${inset.end}px`,
            width,
          }}
        >
          <HomeSpaces
            active
            date="Tuesday, December 8"
            decide={{
              label: "2 to decide",
              title: "To decide",
              open: false,
              view: null,
              onOpen: () => {},
              onClose: () => {},
            }}
            draftKey="cross-space-drag"
            greeting="Good morning"
            layout={base}
            loops={[]}
            onAsk={asked}
            strip={null}
            viewOf={(widget) => ({
              title: widget.title ?? widget.id,
              making: false,
              updatedAt: clock.now(),
              renderBody: () => crossSpaceBody(widget),
            })}
          />
        </SpaceChrome>
      </SpaceChromeFrame>
      <Toaster />
    </CommaI18nProvider>
  );
  await frames(60);

  const tallRect = box(card("TallSource"));
  expect(tallRect.height).toBeGreaterThanOrEqual(280);
  const [, workDot] = screen.getAllByTestId("home-space-dot");
  const dotBox = box(workDot!);
  const startX = tallRect.left + tallRect.width / 2;
  const startY = tallRect.top + 30;
  const dotX = dotBox.left + dotBox.width / 2;
  const dotY = dotBox.top + dotBox.height / 2;

  // Drag TallSource over unmounted Space "Work" dot and dwell > 500ms so turnTo mounts Space B.
  await fire(card("TallSource"), "pointerdown", startX, startY);
  await fire(window, "pointermove", startX + 10, startY + 10);
  await frames(2);
  await fire(window, "pointermove", dotX, dotY);
  await frames(80); // > 500ms dwell at 60fps + spring settle for WorkExisting

  // Space B mounted with its existing card preserved AND shifted down by TallSource's ~300px height (+ 12px gap).
  const workExisting = card("WorkExisting");
  const targetGrid = workExisting.closest(".comma-widget-grid") as HTMLElement;
  const existingRelTop = box(workExisting).top - box(targetGrid).top;
  expect(existingRelTop).toBeGreaterThanOrEqual(tallRect.height + 8);

  // Escape cancels cleanly and restores both Space A and Space B.
  await act(async () => {
    window.dispatchEvent(
      new KeyboardEvent("keydown", { key: "Escape", bubbles: true })
    );
  });
  await frames(60);
  expect(
    base
      .state()
      .widgets.filter((w) => w.spaceId === homeDefaultSpaceId)
      .map((w) => w.id)
  ).toContain("TallSource");
  expect(
    base
      .state()
      .widgets.filter((w) => w.spaceId === "work")
      .map((w) => w.id)
  ).toEqual(["WorkExisting"]);
});
