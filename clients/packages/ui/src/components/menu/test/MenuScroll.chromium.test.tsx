import "@comma/ui/styles.css";
import "@comma/test-utils/browser-commands";

import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, beforeEach, expect, it } from "vitest";
import { commands, page, userEvent } from "vitest/browser";
import { Button } from "../../Button";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "../Menu";

const items = Array.from({ length: 40 }, (_, index) => `Computer ${index + 1}`);

const anchoredMenu = (rows: readonly string[]) => (
  <MenuTrigger isOpen>
    <Button hierarchy="secondary-gray">Computer</Button>
    <MenuPopover placement="bottom start">
      <Menu aria-label="Computers">
        {rows.map((row) => (
          <MenuItem id={row} key={row}>
            {row}
          </MenuItem>
        ))}
      </Menu>
    </MenuPopover>
  </MenuTrigger>
);

const popover = () =>
  document.querySelector<HTMLElement>('[data-slot="menu-popover"]')!;
const finishMotion = () => {
  for (const animation of document.getAnimations()) animation.finish();
};

beforeEach(async () => {
  await page.viewport(800, 400);
});

afterEach(async () => {
  cleanup();
  await page.viewport(1280, 720);
});

it("an anchored menu taller than the window scrolls inside it, down to its last item", async () => {
  render(anchoredMenu(items));
  await expect.element(page.getByRole("menu")).toBeVisible();
  finishMotion();

  const last = page.getByRole("menuitem", { name: "Computer 40", exact: true });
  const surface = popover();
  const menu = page.getByRole("menu").element();
  const surfaceStyle = getComputedStyle(surface);
  const menuStyle = getComputedStyle(menu);
  expect(surface.getBoundingClientRect().bottom).toBeLessThanOrEqual(
    window.innerHeight
  );
  // The popover shell owns the surface chrome outside ScrollArea so overflowing
  // menus keep their drop shadow, rounded corners, and hairline border unclipped.
  expect(surfaceStyle.overflow).toBe("hidden");
  expect(surfaceStyle.boxShadow).not.toBe("none");
  expect(Number.parseFloat(surfaceStyle.borderRadius)).toBeGreaterThan(0);
  expect(Number.parseFloat(surfaceStyle.borderTopWidth)).toBeGreaterThan(0);
  expect(Number.parseFloat(surfaceStyle.borderBottomWidth)).toBeGreaterThan(0);
  expect(menuStyle.boxShadow).toBe("none");
  expect(menuStyle.borderTopWidth).toBe("0px");
  expect(menuStyle.borderBottomWidth).toBe("0px");
  await expect.element(last).not.toBeInViewport();

  await userEvent.hover(
    page.getByRole("menuitem", { name: "Computer 3", exact: true })
  );
  let focusChangesDuringScroll = 0;
  const onFocusIn = () => {
    focusChangesDuringScroll += 1;
  };
  menu.addEventListener("focusin", onFocusIn);
  await commands.mouseWheel(0, 10_000);
  menu.removeEventListener("focusin", onFocusIn);
  expect(focusChangesDuringScroll).toBe(0);

  // Clipped by the menu's own scroll area, the row is in view only once the
  // menu has scrolled to it, inside the popover.
  await expect.element(last).toBeInViewport({ ratio: 1 });
  const row = last.element().getBoundingClientRect();
  const box = surface.getBoundingClientRect();
  expect(row.top).toBeGreaterThanOrEqual(box.top);
  expect(row.bottom).toBeLessThanOrEqual(box.bottom);

  // Moving the pointer after scrolling immediately restores row hover/focus.
  await userEvent.hover(last);
  await expect.element(last).toHaveFocus();
});

it("a short anchored menu keeps its natural size with nothing to scroll or clip", async () => {
  render(anchoredMenu(items.slice(0, 3)));
  await expect.element(page.getByRole("menu")).toBeVisible();
  finishMotion();

  const surface = popover();
  const scrollArea = surface.querySelector<HTMLElement>('[data-slot="scroll-area"]')!;
  await expect
    .element(page.elementLocator(scrollArea))
    .toHaveAttribute("data-has-overflow-y", "false");
  const surfaceStyle = getComputedStyle(surface);
  const borderY =
    (Number.parseFloat(surfaceStyle.borderTopWidth) || 0) +
    (Number.parseFloat(surfaceStyle.borderBottomWidth) || 0);
  expect(surface.getBoundingClientRect().height).toBeCloseTo(
    page.getByRole("menu").element().getBoundingClientRect().height + borderY,
    0
  );
  // The popover surface keeps its shadow and border around the menu.
  expect(surfaceStyle.boxShadow).not.toBe("none");
  expect(getComputedStyle(scrollArea).overflow).toBe("visible");
});
