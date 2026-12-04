import "@comma/ui/styles.css";

import { MoreHorizontalIcon } from "@comma/ui/components/icons";
import { SettingsSectionView } from "@comma/ui/components/settings-panel";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, describe, expect, it, vi } from "vitest";
import { commands, page } from "vitest/browser";

// A row's action and its dropdown stand side by side: in real Chromium they
// must be one control size at each font size the reader can choose.

let root: Root | undefined;
let host: HTMLDivElement | undefined;
afterEach(async () => {
  await commands.mouseLeaveFrame();
  root?.unmount();
  root = undefined;
  host?.remove();
  host = undefined;
  document.documentElement.style.fontSize = "";
  document.documentElement.classList.remove("dark");
});

const mount = (ui: Parameters<Root["render"]>[0]) => {
  host = document.createElement("div");
  host.style.width = "720px";
  document.body.append(host);
  root = createRoot(host);
  root.render(ui);
  return host;
};

// A stand-in for a row's model picker: a fixed-width button.
const picker = (name: string) => (
  <button className="h-8 w-40 rounded-md border" type="button">
    {name}
  </button>
);

describe("a settings row's action", () => {
  it("matches the row's dropdown in height, radius, border and text", async () => {
    const onPress = vi.fn();
    const container = mount(
      <SettingsSectionView
        section={{
          id: "mesh",
          title: "Computers over the mesh",
          items: [
            {
              id: "mesh.mode",
              title: "Reach my computers",
              description: "Restart Comma to apply.",
              action: { label: "Restart", onPress },
              control: {
                type: "dropdown",
                value: "on",
                items: [
                  { id: "off", label: "Off" },
                  { id: "on", label: "On" },
                ],
              },
            },
          ],
        }}
      />
    );
    const restart = page.getByRole("button", { name: "Restart" });
    await expect.element(restart).toBeInTheDocument();
    const action = restart.element() as HTMLElement;
    const select = Array.from(
      container.querySelectorAll<HTMLElement>('[data-slot="settings-control"] button')
    ).find((button) => button !== action)!;
    expect(select).toHaveTextContent("On");

    // Small, default and large, as Settings › Appearance sets the root size.
    for (const rootFontSize of [14.4, 16, 17.6]) {
      // Reading a box lays the page out again at this size.
      document.documentElement.style.fontSize = `${rootFontSize}px`;
      const a = getComputedStyle(action);
      const s = getComputedStyle(select);
      const actionBox = action.getBoundingClientRect();
      const selectBox = select.getBoundingClientRect();
      expect(actionBox.height).toBeCloseTo(selectBox.height, 1);
      expect(actionBox.top + actionBox.height / 2).toBeCloseTo(
        selectBox.top + selectBox.height / 2,
        1
      );
      expect(a.borderTopLeftRadius).toBe(s.borderTopLeftRadius);
      expect(a.borderTopWidth).toBe(s.borderTopWidth);
      expect(a.borderTopColor).toBe(s.borderTopColor);
      expect(a.fontSize).toBe(s.fontSize);
    }

    await restart.click();
    expect(onPress).toHaveBeenCalledOnce();
  });

  it("renders an icon-only menu trigger at 28px across font sizes with a visible hover fill in light and dark mode", async () => {
    await page.viewport(960, 640);
    const onRemove = vi.fn();
    const container = mount(
      <SettingsSectionView
        section={{
          id: "models",
          title: "Allowed models",
          items: [
            {
              id: "models.opus",
              title: "Claude Opus",
              density: "dense",
              control: {
                type: "menu",
                label: "Actions for Claude Opus",
                icon: <MoreHorizontalIcon className="size-4" />,
                items: [{ id: "remove", label: "Remove", onPress: onRemove }],
              },
            },
          ],
        }}
      />
    );

    const triggerLocator = page.getByRole("button", {
      name: "Actions for Claude Opus",
    });
    await expect.element(triggerLocator).toBeVisible();
    const trigger = triggerLocator.element() as HTMLElement;
    const row = container.querySelector<HTMLElement>('[data-slot="settings-row"]')!;

    for (const rootFontSize of [14.4, 16, 17.6]) {
      document.documentElement.style.fontSize = `${rootFontSize}px`;
      const box = trigger.getBoundingClientRect();
      expect(box.width).toBeCloseTo(28, 1);
      expect(box.height).toBeCloseTo(28, 1);
    }
    document.documentElement.style.fontSize = "";

    for (const dark of [false, true]) {
      document.documentElement.classList.toggle("dark", dark);
      const box = trigger.getBoundingClientRect();
      await commands.mouseMove(box.left + box.width / 2, box.top + box.height / 2);
      const hoveredBg = getComputedStyle(trigger).backgroundColor;
      const rowBg = getComputedStyle(row).backgroundColor;
      expect(hoveredBg).not.toBe("rgba(0, 0, 0, 0)");
      expect(hoveredBg).not.toBe("transparent");
      expect(hoveredBg).not.toBe(rowBg);
    }

    await triggerLocator.click();
    await commands.mouseLeaveFrame();
    const openBg = getComputedStyle(trigger).backgroundColor;
    expect(trigger).toHaveAttribute("aria-expanded", "true");
    expect(openBg).not.toBe("rgba(0, 0, 0, 0)");
    expect(openBg).not.toBe("transparent");
  });

  it("keeps a row's overflow menu before its picker, unpressable until the row is hovered", async () => {
    await page.viewport(960, 640);
    const container = mount(
      <SettingsSectionView
        section={{
          id: "agents",
          title: "Agents",
          items: [
            {
              id: "agents.router",
              title: "Router",
              controlLeading: picker("Built-in"),
              overflow: {
                type: "menu",
                label: "Actions for Router",
                icon: <MoreHorizontalIcon className="size-4" />,
                items: [{ id: "rename", label: "Rename", onPress: vi.fn() }],
              },
            },
            {
              id: "agents.worker",
              title: "Worker",
              controlLeading: picker("Automatic"),
            },
          ],
        }}
      />
    );
    const trigger = page.getByRole("button", { name: "Actions for Router" });
    await expect.element(trigger).toBeInTheDocument();
    const menu = trigger.element() as HTMLElement;
    const slot = container.querySelector<HTMLElement>(
      '[data-slot="settings-row-overflow"]'
    )!;
    const router = page.getByRole("button", { name: "Built-in" }).element();
    const worker = page.getByRole("button", { name: "Automatic" }).element();
    const routerBox = router.getBoundingClientRect();
    const menuBox = menu.getBoundingClientRect();

    // At rest: the pickers end on one edge, the menu before them, unseen and not pressable.
    expect(routerBox.right).toBeCloseTo(worker.getBoundingClientRect().right, 1);
    expect(menuBox.right).toBeLessThanOrEqual(routerBox.left);
    expect(getComputedStyle(slot).opacity).toBe("0");
    expect(
      document.elementFromPoint(
        menuBox.left + menuBox.width / 2,
        menuBox.top + menuBox.height / 2
      )
    ).not.toBe(menu);

    // Hovering the row shows it in place; the picker beside it does not move.
    const title = page.getByText("Router").element().getBoundingClientRect();
    await commands.mouseMove(title.left + 4, title.top + title.height / 2);
    // Its fade runs to its end at once: the state after it, not real time, is under test.
    for (const fade of slot.getAnimations()) fade.finish();
    expect(getComputedStyle(slot).opacity).toBe("1");
    expect(getComputedStyle(slot).pointerEvents).toBe("auto");
    expect(router.getBoundingClientRect()).toEqual(routerBox);
    expect(menu.getBoundingClientRect()).toEqual(menuBox);

    // Its menu open, it stays shown after the pointer leaves the row.
    await trigger.click();
    await expect.element(page.getByRole("menu")).toBeVisible();
    await commands.mouseLeaveFrame();
    await expect.element(trigger).toHaveAttribute("aria-expanded", "true");
    expect(getComputedStyle(slot).opacity).toBe("1");

    // Shut from the keyboard, focus comes back to it, and it stays shown while focused.
    await commands.keyboardPress("Escape");
    for (const animation of document.getAnimations()) animation.finish();
    await expect.element(page.getByRole("menu")).not.toBeInTheDocument();
    await expect.element(trigger).toHaveAttribute("aria-expanded", "false");
    await expect.element(trigger).toHaveFocus();
    for (const fade of slot.getAnimations()) fade.finish();
    expect(getComputedStyle(slot).opacity).toBe("1");
  });
});
