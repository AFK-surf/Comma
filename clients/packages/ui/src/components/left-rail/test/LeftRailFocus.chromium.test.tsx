import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { Menu, MenuItem, MenuPopover, MenuTrigger, SubmenuTrigger } from "../../menu";
import { LEFT_RAIL_WIDTH, LeftRailItemControl } from "../LeftRail";

afterEach(cleanup);

async function untilPage(what: () => boolean) {
  while (!what())
    await new Promise<void>((resolve) => {
      const seen = new MutationObserver(() => {
        seen.disconnect();
        resolve();
      });
      seen.observe(document.body, {
        attributes: true,
        childList: true,
        subtree: true,
      });
    });
}

async function untilFocused(element: HTMLElement) {
  while (document.activeElement !== element)
    await new Promise<void>((resolve) =>
      document.addEventListener("focusin", () => resolve(), { once: true })
    );
}

// A button's ring eases in: settle its transitions, then read where they land.
function settledShadow(element: HTMLElement) {
  for (const animation of element.getAnimations()) animation.finish();
  return getComputedStyle(element).boxShadow;
}

// The rail's account item: a menu whose submenu switches the workspace, as the product's sidebar foot has it.
function AccountRail() {
  return (
    <div style={{ height: 480, width: LEFT_RAIL_WIDTH }}>
      <MenuTrigger>
        <LeftRailItemControl
          item={{
            icon: <span>SD</span>,
            id: "settings",
            label: "Account",
          }}
        />
        <MenuPopover placement="right bottom">
          <Menu aria-label="Account">
            <MenuItem id="settings">Settings</MenuItem>
            <SubmenuTrigger delay={0}>
              <MenuItem id="switch-workspace">Switch workspace</MenuItem>
              <MenuPopover offset={0} placement="right bottom">
                <Menu aria-label="Switch workspace">
                  <MenuItem id="ws-personal">Personal</MenuItem>
                  <MenuItem id="ws-team">Team</MenuItem>
                </Menu>
              </MenuPopover>
            </SubmenuTrigger>
          </Menu>
        </MenuPopover>
      </MenuTrigger>
    </div>
  );
}

it("a pointer-picked workspace leaves no focus ring on the rail's account item", async () => {
  await page.viewport(640, 480);
  render(<AccountRail />);
  const trigger = document.querySelector<HTMLElement>('[data-slot="left-rail-item"]')!;

  await userEvent.click(trigger);
  const switcher = page.getByRole("menuitem", { name: "Switch workspace" });
  await userEvent.hover(switcher);
  await untilPage(
    () => document.querySelector('[aria-label="Switch workspace"]') !== null
  );
  await userEvent.click(page.getByRole("menuitem", { name: "Team" }));
  await untilPage(() => document.querySelector('[role="menu"]') === null);

  // The menu hands focus back to its trigger. Chromium counts that focus as :focus-visible, but the pointer chose,
  // so React Aria does not, and no ring is drawn.
  await untilFocused(trigger);
  expect(trigger.hasAttribute("data-focus-visible")).toBe(false);
  expect(settledShadow(trigger)).toBe("none");
});

it("a keyboard-focused rail item still draws its focus ring", async () => {
  await page.viewport(640, 480);
  render(<AccountRail />);
  const trigger = document.querySelector<HTMLElement>('[data-slot="left-rail-item"]')!;

  await userEvent.keyboard("{Tab}");
  await untilPage(() => trigger.hasAttribute("data-focus-visible"));

  expect(document.activeElement).toBe(trigger);
  expect(settledShadow(trigger)).toContain("0px 0px 0px 4px");
});
