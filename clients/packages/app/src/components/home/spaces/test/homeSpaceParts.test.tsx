import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { act, fireEvent, render, screen } from "@comma/test-utils/render";
import { CommaI18nProvider } from "@comma/i18n/react";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { HomeSpaceMenu, type HomeSpaceMenuActions } from "../HomeSpaceMenu";
import { HomeSpacePane } from "../HomeSpacePanes";
import { PaneTravel } from "../paneTravel";
import { WidgetDrag, type WidgetDragHost } from "../widgetDrag";
import { SpaceInLabel, SpaceSelect } from "../HomeSpacePanes";
import type { HomeSpaceRecord } from "../homeLayoutModel";

let clock: ReturnType<typeof createVirtualUiClock>;
let restore: () => void;
beforeEach(() => {
  clock = createVirtualUiClock();
  restore = installUiClock(clock);
});
afterEach(() => restore());

it("does not lift a card that went while a finger held it", () => {
  const root = document.createElement("div");
  const card = root.appendChild(document.createElement("div"));
  card.dataset.widgetId = "rain";
  document.body.append(root);
  const held = vi.fn();
  const grid = { layout: { rects: new Map([["rain", {}]]) }, rows: [], hold: held };
  const drag = new WidgetDrag(root, {
    activeSpace: () => "home",
    grid: () => grid,
    held,
  } as unknown as WidgetDragHost);
  card.dispatchEvent(
    new PointerEvent("pointerdown", {
      bubbles: true,
      isPrimary: true,
      pointerId: 1,
      pointerType: "touch",
    })
  );
  // Drawn anew elsewhere: the store has it, and this one is no card any more.
  card.remove();
  clock.advance(400);
  expect(held).not.toHaveBeenCalled();
  expect(drag.carrying).toBeUndefined();
  drag.dispose();
  root.remove();
});

const escape = () =>
  act(() => {
    document.body.dispatchEvent(
      new KeyboardEvent("keydown", { bubbles: true, key: "Escape" })
    );
  });

it("leaves Esc to what is under a pane that is on its way out", () => {
  const onClose = vi.fn();
  const travel = new PaneTravel(() => {});
  const pane = (leaving: boolean) => (
    <CommaI18nProvider locale="en">
      <HomeSpacePane
        label="To decide"
        leaving={leaving}
        onClose={onClose}
        testId="pane"
        travel={travel}
      >
        Reply
      </HomeSpacePane>
    </CommaI18nProvider>
  );
  const { rerender } = render(pane(false));
  escape();
  expect(onClose).toHaveBeenCalledTimes(1);
  rerender(pane(true));
  expect(screen.getByTestId("pane")).toBeInTheDocument();
  escape();
  expect(onClose).toHaveBeenCalledTimes(1);
});

it("unifies the back arrow and pane title into one clickable button", () => {
  const onClose = vi.fn();
  const travel = new PaneTravel(() => {});
  render(
    <CommaI18nProvider locale="en">
      <HomeSpacePane
        label="6 items to decide"
        leaving={false}
        onClose={onClose}
        testId="pane"
        title="6 items to decide"
        travel={travel}
      >
        Reply
      </HomeSpacePane>
    </CommaI18nProvider>
  );
  const backButton = screen.getByTestId("home-space-back");
  const titleText = screen.getByText("6 items to decide");
  expect(backButton).toContainElement(titleText);
  expect(backButton).not.toHaveAttribute("title");
  expect(backButton.closest("header")?.querySelectorAll("button")).toHaveLength(1);
  fireEvent.click(titleText);
  expect(onClose).toHaveBeenCalledTimes(1);
});

it("renders pane header trailing controls in-flow alongside the unified back title", () => {
  const travel = new PaneTravel(() => {});
  render(
    <CommaI18nProvider locale="en">
      <HomeSpacePane
        label="6 items to decide"
        leaving={false}
        onClose={() => {}}
        testId="pane"
        title="6 items to decide"
        trailing={<button type="button">Refresh</button>}
        travel={travel}
      >
        Reply
      </HomeSpacePane>
    </CommaI18nProvider>
  );
  const backButton = screen.getByTestId("home-space-back");
  const header = backButton.closest("header");
  const refreshButton = screen.getByRole("button", { name: "Refresh" });
  expect(header).not.toBeNull();
  expect(header).toContainElement(refreshButton);
  const titleHeading = backButton.closest("h2");
  const trailingBox = refreshButton.closest(".comma-space-pane-trailing");
  expect(titleHeading?.parentElement).toBe(header);
  expect(trailingBox?.parentElement).toBe(header);
  expect(titleHeading?.nextElementSibling).toBe(trailingBox);
});

it("SpaceSelect and SpaceInLabel render Space icon and update live on icon change or deletion", () => {
  const homeSpace: HomeSpaceRecord = {
    id: "home",
    isDefault: true,
    name: "",
  };
  const tripSpace: HomeSpaceRecord = {
    icon: "star",
    id: "trip",
    isDefault: false,
    name: "Kyoto trip",
  };

  const { rerender } = render(
    <SpaceSelect onChange={() => {}} spaceId="home" spaces={[homeSpace, tripSpace]} />
  );

  const trigger = screen.getByTestId("home-widget-space");
  // Default Home space renders Home icon SVG + chevron SVG
  expect(trigger.querySelectorAll("svg").length).toBe(2);
  expect(trigger.textContent).toContain("Home");

  // Switch to custom space with Invar icon
  rerender(
    <SpaceSelect onChange={() => {}} spaceId="trip" spaces={[homeSpace, tripSpace]} />
  );
  const starIconMarkup = trigger.querySelector("svg")?.innerHTML ?? "";
  expect(starIconMarkup.length).toBeGreaterThan(0);
  expect(trigger.textContent).toContain("Kyoto trip");

  // Live update: Space icon changes to another Invar icon while picker stays mounted
  const tripWithRocket: HomeSpaceRecord = { ...tripSpace, icon: "rocket" };
  rerender(
    <SpaceSelect
      onChange={() => {}}
      spaceId="trip"
      spaces={[homeSpace, tripWithRocket]}
    />
  );
  const rocketIconMarkup = trigger.querySelector("svg")?.innerHTML ?? "";
  expect(rocketIconMarkup).not.toBe(starIconMarkup);

  // Live update: Space icon changes to an Emoji while picker stays mounted
  const tripWithEmoji: HomeSpaceRecord = { ...tripSpace, icon: "🎋" };
  rerender(
    <SpaceSelect
      onChange={() => {}}
      spaceId="trip"
      spaces={[homeSpace, tripWithEmoji]}
    />
  );
  expect(trigger.querySelector(".comma-space-emoji")?.textContent).toBe("🎋");

  // Dropdown menu item also reflects the live updated emoji icon
  fireEvent.click(trigger);
  const tripMenuItem = screen.getByRole("menuitemradio", { name: /Kyoto trip/ });
  expect(tripMenuItem.querySelector(".comma-space-emoji")?.textContent).toBe("🎋");

  // Edge case: targeted Space is deleted -> gracefully falls back to default Home space
  rerender(<SpaceSelect onChange={() => {}} spaceId="trip" spaces={[homeSpace]} />);
  expect(trigger.querySelector(".comma-space-emoji")).toBeNull();
  expect(trigger.querySelectorAll("svg").length).toBe(2);
  expect(trigger.textContent).toContain("Home");

  // Single-space SpaceInLabel also updates reactively
  const single = render(<SpaceInLabel space={tripWithEmoji} />);
  expect(single.container.querySelector(".comma-space-emoji")?.textContent).toBe("🎋");
  single.rerender(<SpaceInLabel space={homeSpace} />);
  expect(single.container.querySelector(".comma-space-emoji")).toBeNull();
  expect(single.container.querySelector("svg")).not.toBeNull();
});

it("HomeSpaceMenu renders Space actions without a Connected apps item or trailing separator", () => {
  const trigger = document.createElement("div");
  document.body.append(trigger);
  const actions: HomeSpaceMenuActions = {
    changeIcon: vi.fn(),
    deleteSpace: vi.fn(),
    edit: vi.fn(),
    remove: vi.fn(),
    rename: vi.fn(),
    resize: vi.fn(),
    send: vi.fn(),
    theme: vi.fn(),
  };
  const customSpace: HomeSpaceRecord = {
    id: "launch",
    isDefault: false,
    name: "Launch",
  };
  const { unmount } = render(
    <CommaI18nProvider locale="en">
      <HomeSpaceMenu
        actions={actions}
        editing={undefined}
        isOpen
        onOpenChange={() => {}}
        spaces={[customSpace]}
        state={{
          offsets: null,
          target: { bare: false, kind: "space", space: customSpace },
          trigger: { current: trigger },
        }}
      />
    </CommaI18nProvider>
  );

  const menu = screen.getByTestId("home-space-menu");
  expect(screen.getByRole("menuitem", { name: "Edit layout" })).toBeInTheDocument();
  expect(
    screen.getByRole("menuitem", { name: "Space theme\u2026" })
  ).toBeInTheDocument();
  expect(
    screen.getByRole("menuitem", { name: "Change icon\u2026" })
  ).toBeInTheDocument();
  expect(screen.getByRole("menuitem", { name: "Rename" })).toBeInTheDocument();
  expect(screen.getByRole("menuitem", { name: "Delete Space" })).toBeInTheDocument();
  expect(screen.queryByRole("menuitem", { name: "Connected apps" })).toBeNull();
  expect(menu.querySelector("[role='separator']")).toBeNull();

  unmount();
  trigger.remove();
});
